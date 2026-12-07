# The snapshot store on the NAS, with snapshots.garage.enable: Garage, an S3 server that keeps
# each object as a list of content-addressed blocks plus metadata. Unlike Versity's POSIX backend
# (versitygw.nix), completing a multipart upload only writes metadata, so each byte of a snapshot
# crosses the network to the NAS once, and copying a snapshot into tags/ shares its blocks.
#
# The blocks go through gocryptfs onto the NFS export's orb-snapshots directory, encrypted with
# litestream.key, like the backups (backups.nix). Garage's metadata, a SQLite database, stays on
# the server's disk (/var/lib/amp-orbs/garage-meta); without it the blocks cannot be read, so it is
# also snapshotted to the NAS every 6 hours. The bucket amp-orbs and the key from s3.env are made
# on first start. docs/reference.md, Snapshot store.
#
# Returns the container image (nixos.nix gives it to K3s, which imports it: no registry, no
# download) and the resources.
{ pkgs, nas, s3 }:
let
  garage = pkgs.garage_2;

  config = pkgs.writeTextDir "etc/garage.toml" ''
    metadata_dir = "/meta"
    data_dir = "/plain/data"
    metadata_snapshots_dir = "/plain/meta-snapshots"
    metadata_auto_snapshot_interval = "6h"
    db_engine = "sqlite"
    replication_factor = 1
    # The objectstore plugin reads snapshots in 16 MiB ranges, and Garage reads whole blocks, so
    # blocks of the same size (aligned: atelet's parts are 32 MiB) read nothing extra from the
    # NAS. "MiB", not "M": Garage reads M as 10^6.
    block_size = "16MiB"
    # Snapshots are already zstd-compressed.
    compression_level = "none"
    # Blocks waiting to be written to the NAS are held in memory; past this, uploads wait. The
    # default (256 MiB) plus two 32 MiB-part uploads at 100 MiB/s outran the 1 GiB limit.
    block_ram_buffer_max = "128MiB"
    rpc_bind_addr = "127.0.0.1:3901"
    rpc_public_addr = "127.0.0.1:3901"
    rpc_secret_file = "/meta/rpc_secret"

    [s3_api]
    # The region the objectstore plugin signs with (orbs.nix, snapshots.eks.region).
    s3_region = "us-east-1"
    api_bind_addr = "[::]:3900"
  '';

  image = pkgs.dockerTools.buildLayeredImage {
    name = "amp-orbs.local/garage";
    contents = [ garage pkgs.gocryptfs pkgs.fuse pkgs.busybox config ];
    extraCommands = "mkdir -p tmp";
  };
in
{
  inherit image;
  resources = [
    {
      apiVersion = "v1";
      kind = "Service";
      metadata = { name = "garage"; namespace = "ate-system"; };
      spec = {
        selector.app = "garage";
        ports = [{ name = "api"; port = 3900; targetPort = 3900; }];
      };
    }
    {
      apiVersion = "apps/v1";
      kind = "Deployment";
      metadata = { name = "garage"; namespace = "ate-system"; };
      spec = {
        replicas = 1;
        strategy.type = "Recreate";
        selector.matchLabels.app = "garage";
        template = {
          metadata.labels.app = "garage";
          spec = {
            containers = [{
              name = "garage";
              image = "${image.imageName}:${image.imageTag}";
              imagePullPolicy = "Never";
              # Mounting a FUSE filesystem needs a privileged container.
              securityContext.privileged = true;
              command = [ "sh" "-ec" ''
                # An empty directory gets a new gocryptfs master key, stored in it encrypted with
                # litestream.key (the server's /var/lib/amp-orbs; keep a copy off the machine).
                [ -e /cipher/gocryptfs.conf ] || gocryptfs -q -init -passfile /key/litestream.key /cipher
                mkdir -p /plain
                gocryptfs -q -passfile /key/litestream.key /cipher /plain
                mkdir -p /plain/data /plain/meta-snapshots
                [ -s /meta/rpc_secret ] || { umask 077; od -An -tx1 -N32 /dev/urandom | tr -d ' \n' > /meta/rpc_secret; }

                garage -c /etc/garage.toml server &
                server=$!
                g() { garage -c /etc/garage.toml "$@"; }
                until g status >/dev/null 2>&1; do kill -0 $server; sleep 1; done
                # First start: give this node all of the store, then the bucket and the key.
                if g status | grep -q 'NO ROLE ASSIGNED'; then
                  g layout assign -z nas -c 10T "$(g node id -q | cut -c1-16)"
                  g layout apply --version 1
                fi
                g bucket info amp-orbs >/dev/null 2>&1 || g bucket create amp-orbs
                g key info "$AWS_ACCESS_KEY_ID" >/dev/null 2>&1 ||
                  g key import --yes -n orb-snapshots "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY"
                g bucket allow --read --write --owner amp-orbs --key "$AWS_ACCESS_KEY_ID"
                touch /tmp/ready
                wait $server
              '' ];
              ports = [{ containerPort = 3900; name = "api"; }];
              env = [
                (s3 "AWS_ACCESS_KEY_ID" "AWS_ACCESS_KEY_ID")
                (s3 "AWS_SECRET_ACCESS_KEY" "AWS_SECRET_ACCESS_KEY")
              ];
              readinessProbe = { exec.command = [ "test" "-e" "/tmp/ready" ]; periodSeconds = 5; };
              # Restart the container if gocryptfs exits, which leaves /plain unreadable. The NFS
              # mount is hard, so while the NAS restarts the check hangs and requests wait;
              # restarting then would drop them, so it has to fail for 5 minutes first.
              livenessProbe = {
                exec.command = [ "test" "-d" "/plain/data" ];
                periodSeconds = 10;
                timeoutSeconds = 10;
                failureThreshold = 30;
              };
              resources = {
                # It held 880 MB copying two uploads at once into a slow NAS, and was OOM-killed at 1 GiB.
                requests = { cpu = "250m"; memory = "512Mi"; };
                limits.memory = "3Gi";
              };
              volumeMounts = [
                { name = "data"; mountPath = "/cipher"; subPath = "orb-snapshots"; }
                { name = "meta"; mountPath = "/meta"; }
                { name = "key"; mountPath = "/key"; readOnly = true; }
              ];
            }];
            volumes = [
              { name = "data"; nfs = { inherit (nas) server path; }; }
              # The server's disk (orbs.nix pins this Deployment to the server).
              { name = "meta"; hostPath = { path = "/var/lib/amp-orbs/garage-meta"; type = "DirectoryOrCreate"; }; }
              # The backups' key (nixos.nix copies it into this namespace).
              { name = "key"; secret = { secretName = "orb-snapshots-key"; defaultMode = 256; }; } # 0400
            ];
          };
        };
      };
    }
    # ate-system denies ingress by default; let only the runtime in.
    {
      apiVersion = "networking.k8s.io/v1";
      kind = "NetworkPolicy";
      metadata = { name = "garage"; namespace = "ate-system"; };
      spec = {
        podSelector.matchLabels.app = "garage";
        policyTypes = [ "Ingress" ];
        ingress = [{
          from = [{ podSelector.matchExpressions = [{ key = "app"; operator = "In"; values = [ "ate-api-server" "atelet" ]; }]; }];
          ports = [{ protocol = "TCP"; port = "api"; }];
        }];
      };
    }
  ];
}
