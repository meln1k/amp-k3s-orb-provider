# NixOS module for every machine of the cluster: K3s, the orbs, and the apps platform. The
# server deploys the cluster's resources as K3s auto-deploying manifests, so `nixos-rebuild switch`
# installs and upgrades everything. Import it from this repo's flake as nixosModules.default; see
# the README.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.amp-orbs;
  server = cfg.role == "server";
  k3s = config.services.k3s.package;
  # The server's credentials and generated keys, root-only (README, step 2).
  stateDir = "/var/lib/amp-orbs";

  registries = pkgs.writeText "registries.yaml" ''
    # The apps platform (platform/registry.yaml): app images from the in-cluster registry's fixed
    # ClusterIP.
    mirrors:
      "registry.registry.svc:8080":
        endpoint: ["http://10.43.0.50:8080"]
  '';

  # The apps platform's manifests name apps.example.com where the apps' domain goes, and
  # 192.0.2.1/32 where the server's address goes.
  platform = file: pkgs.writeText (baseNameOf file)
    (builtins.replaceStrings [ "apps.example.com" "192.0.2.1/32" ] [ cfg.appsDomain "${cfg.nodeIP}/32" ]
      (builtins.readFile file));
  # Each becomes the K3s manifest amp-apps-<name>.yaml. The names stay fixed: tmpfiles never
  # removes the link of a manifest that is renamed or dropped (ExecStartPre below does).
  # coredns-custom.yaml is applied by amp-orbs-secrets instead, which restarts CoreDNS after it.
  platformFiles = {
    cert-manager = ./platform/cert-manager.yaml;
    tailscale = ./platform/tailscale.yaml;
    traefik = ./platform/traefik.yaml;
    apps = ./platform/apps.yaml;
    tasks = ./platform/tasks.yaml;
    registry = ./platform/registry.yaml;
    # It needs cert-manager's CRDs; K3s retries it every 15 s until cert-manager is up.
    certs-letsencrypt = ./platform/certs/letsencrypt.yaml;
  };
  manifestDir = "/var/lib/rancher/k3s/server/manifests";

  # Creates the Secrets the manifests refer to from the files in stateDir, so no secret enters
  # the Nix store. kubectl reads each value from its file, never from its arguments.
  secrets = pkgs.writeShellScript "amp-orbs-secrets" ''
    set -euo pipefail
    export KUBECONFIG=/etc/rancher/k3s/k3s.yaml PATH=${lib.makeBinPath [ k3s pkgs.openssl pkgs.coreutils pkgs.gnugrep ]}
    umask 077
    mkdir -p ${stateDir}
    cd ${stateDir}
    for f in orb-provider-token cloudflare-api-token ts-oauth-client-id ts-oauth-client-secret; do
      [ -s "$f" ] || { echo "missing ${stateDir}/$f (README, step 2)" >&2; exit 1; }
    done
    # Generated once: the snapshot gateway's credentials.
    [ -e s3.env ] || printf 'AWS_ACCESS_KEY_ID=%s\nAWS_SECRET_ACCESS_KEY=%s\n' \
      "$(openssl rand -hex 10)" "$(openssl rand -hex 24)" > s3.env

    until kubectl get --raw /readyz >/dev/null 2>&1; do sleep 5; done
    # secret <namespace> <name> <kubectl create secret generic arguments>...
    secret() {
      local ns=$1 name=$2; shift 2
      kubectl get namespace "$ns" >/dev/null 2>&1 || kubectl create namespace "$ns" >/dev/null ||
        kubectl get namespace "$ns" >/dev/null # K3s created it in between
      kubectl -n "$ns" create secret generic "$name" "$@" --dry-run=client -o yaml | kubectl apply -f -
    }
    secret ate-system orb-snapshots-s3 --from-env-file=s3.env
    secret amp-orbs amp-orb-spawner --from-file=AMP_ORB_PROVIDER_TOKEN=orb-provider-token
    secret tailscale operator-oauth --from-file=client_id=ts-oauth-client-id \
      --from-file=client_secret=ts-oauth-client-secret
    secret cert-manager cloudflare-api-token --from-file=api-token=cloudflare-api-token
    ${lib.optionalString cfg.monitoring.enable ''
      [ -e grafana-admin-password ] || openssl rand -base64 32 > grafana-admin-password
      secret monitoring grafana-admin --from-literal=admin-user=admin \
        --from-file=admin-password=grafana-admin-password
    ''}
    ${lib.optionalString (cfg.backups.nas != null) ''
      # Generated once. Without litestream.key the backups on the NAS cannot be read: keep a copy
      # off this machine (README, step 2).
      [ -e litestream-s3.env ] || printf 'AWS_ACCESS_KEY_ID=%s\nAWS_SECRET_ACCESS_KEY=%s\n' \
        "$(openssl rand -hex 10)" "$(openssl rand -hex 24)" > litestream-s3.env
      [ -e litestream.key ] || openssl rand -base64 32 > litestream.key
      secret backups versitygw-s3 --from-env-file=litestream-s3.env
      secret backups litestream-key --from-file=litestream.key
      secret apps litestream --from-env-file=litestream-s3.env
    ''}
    ${lib.optionalString cfg.snapshots.garage.enable ''
      # The NAS snapshot store encrypts paused orbs with the backups' key (garage.nix).
      secret ate-system orb-snapshots-key --from-file=litestream.key
    ''}

    # CoreDNS reads the custom server blocks only when it starts, so restart it after a change.
    out=$(kubectl apply -f ${platform ./platform/coredns-custom.yaml})
    echo "$out"
    if grep -Eq ' (created|configured)$' <<<"$out"; then
      until kubectl -n kube-system get deploy/coredns >/dev/null 2>&1; do sleep 5; done
      kubectl -n kube-system rollout restart deploy/coredns
    fi
  '';
in
{
  options.services.amp-orbs = {
    enable = lib.mkEnableOption "a K3s node for Amp orbs";
    role = lib.mkOption {
      type = lib.types.enum [ "server" "apps" "burst" "tasks" ];
      description = ''
        server: the K3s server, with the shared services and orbs.
        apps: the apps platform and the apps, and orbs when the server is full. burst: orbs when
        the server is full, like the apps machine, and tasks, never apps; shut it down when you do not need it.
        tasks: compute tasks only, never apps or orbs; Kubernetes system pods may still run here.
      '';
    };
    preferOrbs = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Burst only: the scheduler favours this machine for orbs while it is up and has room,
        rather than the server, such as a fast desktop; a preference, not an order. It gets the
        amp-orbs/prefer-orbs label, which orb workers prefer, and no burst taint.
      '';
    };
    nodeIP = lib.mkOption {
      type = lib.types.str;
      example = "192.168.1.10";
      description = ''
        The IPv4 address the other machines reach this one at, on the LAN. Without it, K3s exits
        when the network hands out a new IPv6 prefix.
      '';
    };
    serverAddr = lib.mkOption {
      type = lib.types.str;
      example = "https://192.168.1.10:6443";
      description = "Not on the server: the server's API.";
    };
    tokenFile = lib.mkOption {
      type = lib.types.str;
      example = "/root/k3s-token";
      description = "Not on the server: a copy of the server's /var/lib/rancher/k3s/server/node-token.";
    };
    appsDomain = lib.mkOption {
      type = lib.types.strMatching "([a-z0-9]([a-z0-9-]*[a-z0-9])?\\.)+[a-z]{2,}";
      example = "apps.example.com";
      description = "Server only: the apps' domain, in a zone on Cloudflare.";
    };
    monitoring.enable = lib.mkEnableOption ''
      provider-managed cluster monitoring on the server, served at grafana.<appsDomain>.
      Set on the server only; Prometheus keeps 7 days of metrics on a 10 GiB local volume
    '';
    smartMetrics.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Write this machine's disk SMART health, SSD wear and temperature every 15 minutes to
        /var/lib/amp-orbs-metrics, where monitoring's node-exporter reads them (smart-metrics.nix).
        Harmless without monitoring.
      '';
    };
    backups.nas = lib.mkOption {
      type = lib.types.nullOr (lib.types.submodule {
        options = {
          server = lib.mkOption { type = lib.types.str; example = "192.168.1.5"; };
          path = lib.mkOption { type = lib.types.str; example = "/var/nfs/shared/backups"; };
        };
      });
      default = null;
      description = ''
        Server only: an NFS export, writable by root from the server, where apps' SQLite backups
        (Litestream) are stored, encrypted (backups.nix). They go in its litestream directory.
        Null: no backup gateway.
      '';
    };
    snapshots.garage = {
      enable = lib.mkEnableOption ''
        Garage on the server, storing snapshots on backups.nas, encrypted with litestream.key
        (garage.nix). On its own it only runs next to the Versity gateway, empty, so snapshots can
        be copied into it; snapshots.garage.serve then points orbs at it
      '';
      serve = lib.mkEnableOption ''
        storing and reading paused orbs in Garage instead of the Versity gateway on the server's
        disk. Copy the existing snapshots over first, or every orb whose snapshot stays behind
        fails to wake and is deleted
      '';
      nasPath = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "/k8s_s3_storage";
        description = ''
          The export's path for Garage's NFS mount, when it differs from backups.nas.path: a NAS
          that serves NFSv4 under another path than NFSv3, such as a UniFi UNAS. The kubelet
          mounts without a version, so the path picks it. Null: backups.nas.path.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      assertions = [{
        assertion = cfg.preferOrbs -> cfg.role == "burst";
        message = "services.amp-orbs.preferOrbs is for burst machines only.";
      } {
        assertion = cfg.monitoring.enable -> server;
        message = "services.amp-orbs.monitoring.enable is for the server only.";
      } {
        assertion = cfg.snapshots.garage.enable -> server && cfg.backups.nas != null;
        message = "services.amp-orbs.snapshots.garage.enable is for the server only and needs backups.nas.";
      } {
        assertion = cfg.snapshots.garage.serve -> cfg.snapshots.garage.enable;
        message = "services.amp-orbs.snapshots.garage.serve needs snapshots.garage.enable.";
      } {
        # atelet mounts each orb's rootfs with overlayfs "lowerdir+": 6.7+, or 6.6.23+ (backport).
        assertion = cfg.role == "tasks" || lib.versionAtLeast config.boot.kernelPackages.kernel.version "6.6.23";
        message = "services.amp-orbs needs Linux 6.7+ or 6.6.23+ (overlayfs lowerdir+); set boot.kernelPackages.";
      } {
        # platform/tasks.yaml's MutatingAdmissionPolicy is admissionregistration.k8s.io/v1 from 1.36.
        assertion = server -> lib.versionAtLeast k3s.version "1.36";
        message = "services.amp-orbs needs K3s 1.36+ on the server; set services.k3s.package = pkgs.k3s_1_36.";
      }];

      boot.kernel.sysctl = {
        # gVisor mirrors every memory mapping of an orb into one host process.
        "vm.max_map_count" = 4194304;
        # Substrate's kind setup enables these for gVisor pod-to-pod loopback networking.
        "net.ipv4.conf.all.proxy_arp" = 1;
        "net.ipv6.conf.all.proxy_ndp" = 1;
        "fs.inotify.max_user_instances" = 8192;
        "fs.inotify.max_user_watches" = 1048576;
      };
      environment.etc."rancher/k3s/registries.yaml".source = registries;
      # K3s reads it only when it starts.
      systemd.services.k3s.restartTriggers = [ registries ];

      # Read by node-exporter (monitoring.nix) as /host/root/var/lib/amp-orbs-metrics; it runs as
      # nobody, hence a world-readable directory apart from the root-only stateDir.
      systemd.services.amp-orbs-smart-metrics = lib.mkIf cfg.smartMetrics.enable {
        description = "Write disk SMART metrics for node-exporter";
        serviceConfig = {
          Type = "oneshot";
          StateDirectory = "amp-orbs-metrics";
          StateDirectoryMode = "0755";
          ExecStart = "${import ./smart-metrics.nix { inherit pkgs; }} \${STATE_DIRECTORY}";
        };
      };
      systemd.timers.amp-orbs-smart-metrics = lib.mkIf cfg.smartMetrics.enable {
        wantedBy = [ "timers.target" ];
        timerConfig = { OnBootSec = "2min"; OnUnitActiveSec = "15min"; };
      };

      # Workaround for a Substrate bug: to checkpoint an orb, the gVisor worker moves its sandbox
      # into a cgroup <uid>-_ckpt whose memory.high is the worker's memory limit minus what the pod
      # already uses. After a resume that is below the sandbox's own memory, and with no swap every
      # allocation then stalls at memory.high: the pause hangs until the provider's 600 s timeout,
      # and the orb is lost on its next resume (docs/reference.md, Paused orbs that hang). Lifting
      # the cap unsticks it within seconds; the pod's memory.max still applies.
      systemd.services.amp-orbs-ckpt-memory = lib.mkIf (cfg.role != "tasks") {
        description = "Lift memory.high on gVisor checkpoint cgroups";
        wantedBy = [ "multi-user.target" ];
        script = ''
          while :; do
            find /sys/fs/cgroup/kubepods.slice -maxdepth 5 -type d -name '*-_ckpt' 2>/dev/null |
              while read -r d; do
                h=$(cat "$d/memory.high" 2>/dev/null) || continue
                if [ "$h" != max ] && echo max > "$d/memory.high" 2>/dev/null; then
                  echo "lifted memory.high $h -> max on $d"
                fi
              done
            sleep 1
          done
        '';
        serviceConfig.Restart = "always";
      };

      services.k3s = {
        enable = true;
        role = if server then "server" else "agent";
        nodeIP = cfg.nodeIP;
        serverAddr = lib.mkIf (!server) cfg.serverAddr;
        tokenFile = lib.mkIf (!server) cfg.tokenFile;
        # K3s sets labels and taints when a node registers. Orbs run only where atelet runs, on
        # nodes with the gvisor label, which task-only machines lack. The apps machine has a
        # PreferNoSchedule taint, so orbs take it only when the server is full; the apps
        # platform's namespaces tolerate it and put their pods there (platform/*.yaml). Apps
        # themselves (the apps namespace) also run on the server, which has no taint. Burst
        # machines have the same kind of taint, so orbs that do not fit on the server go to them
        # or the apps machine, whichever scores higher (mostly the one with more free CPU and
        # memory). They never run apps (no runs-apps label). The tasks namespace's pods run on
        # the burst and task-only machines (runs-tasks label), never on the server or apps machine.
        nodeLabel = lib.optional (cfg.role != "tasks") "ate.dev/sandboxClass=gvisor" ++ {
          server = [ "amp-orbs/runs-apps=true" ];
          apps = [ "amp-orbs/role=apps" "amp-orbs/runs-apps=true" ];
          burst = [ "amp-orbs/role=burst" "amp-orbs/runs-tasks=true" ];
          tasks = [ "amp-orbs/role=tasks" "amp-orbs/runs-tasks=true" ];
        }.${cfg.role} ++ lib.optional cfg.preferOrbs "amp-orbs/prefer-orbs=true";
        # A preferOrbs machine has no taint: the scheduler weighs an untolerated PreferNoSchedule
        # taint (3) above a preferred node affinity (2), so with it the label would lose.
        nodeTaint = {
          server = [ ];
          apps = [ "amp-orbs/apps=true:PreferNoSchedule" ];
          burst = lib.optional (!cfg.preferOrbs) "amp-orbs/burst=true:PreferNoSchedule";
          tasks = [ ];
        }.${cfg.role};
        # CPU kept out of what pods can request, for K3s itself (API server, kubelet, containerd)
        # and the host. Orbs request their whole CPU, so without it they could book every core.
        # No memory reserved: memory decides how many orbs fit.
        extraKubeletConfig = {
          kubeReserved.cpu = "500m";
          systemReserved.cpu = "500m";
          # Burstable pods, orb workers among them, may swap, in proportion to their memory
          # request (request / node memory x swap); without it the kubelet gives every container
          # memory.swap.max 0. gVisor keeps an orb's memory in shmem, which only swap can take
          # off the node's RAM: with none, an orb at its size has nothing to give back, and the
          # worker's memory guard kills it (docs/reference.md, Running out of memory). Needs swap
          # on the machine; with none it changes nothing.
          memorySwap.swapBehavior = "LimitedSwap";
        };
      };

      networking.firewall = {
        # Pods reach the node's own ports (the API, the kubelet) through these.
        trustedInterfaces = [ "cni0" "flannel.1" ];
        # The machines talk to each other on these: the kubelet (the API reaches it for logs and
        # exec) and flannel's VXLAN. The server also opens the API, below.
        allowedTCPPorts = [ 10250 ];
        allowedUDPPorts = [ 8472 ];
      };
    }

    # A burst machine's shutdown waits until its orbs are paused and their snapshots are on the
    # server: woken elsewhere, an orb whose snapshot stayed here fails and is deleted. A logind
    # delay lock holds the shutdown while shutdown-drain/ cordons the node and waits; the
    # kubelet's own graceful shutdown is off, since it stops atelet, which uploads, minutes after
    # the orbs pause (docs/reference.md, Machine roles).
    (lib.mkIf (cfg.role == "burst") {
      services.logind.settings.Login.InhibitDelayMaxSec = "1h";
      systemd.services.amp-orbs-shutdown-drain = {
        description = "Pause this machine's orbs and upload their snapshots before it shuts down";
        wantedBy = [ "multi-user.target" ];
        after = [ "k3s.service" ];
        environment = {
          CONSOLE_FONT = "${pkgs.terminus_font}/share/consolefonts/ter-v32n.psf.gz";
          # k3s kubectl and crictl warn on every call without it.
          HOME = "/root";
        };
        path = [ k3s pkgs.kbd pkgs.coreutils config.systemd.package ];
        serviceConfig = {
          ExecStart = "${pkgs.buildGoModule {
            pname = "amp-orbs-shutdown-drain";
            version = "0";
            src = ./shutdown-drain;
            vendorHash = "sha256-HbQtK3Gw03CfMGiW+56XWakds/Ikk3jdETtzTRLdF8Y=";
          }}/bin/shutdown-drain serve";
          # Also after a failure; a real shutdown's stop job wins over the restart.
          Restart = "always";
          RestartSec = "30s";
        };
      };
      # A suspend would cut its orbs off without a pause, and they would be lost: refuse it, also
      # the desktop's idle suspend. Shut the machine down instead.
      systemd.services.amp-orbs-no-sleep = {
        description = "Refuse to suspend a machine that holds orbs";
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          ExecStart = "${config.systemd.package}/bin/systemd-inhibit --what=sleep --mode=block --who=amp-orbs --why=\"Orbs run here\" ${pkgs.coreutils}/bin/sleep infinity";
          Restart = "always";
        };
      };
    })

    (lib.mkIf server {
      services.k3s = {
        # The apps platform brings its own Traefik on the tailnet.
        disable = [ "traefik" "servicelb" ];
        manifests = {
          amp-orbs.content = import ./orbs.nix { inherit lib pkgs cfg; kubernetesVersion = k3s.version; };
        } // lib.optionalAttrs (cfg.backups.nas != null) {
          amp-backups.content = import ./backups.nix { inherit (cfg.backups) nas; };
        } // lib.optionalAttrs cfg.monitoring.enable {
          amp-monitoring.content = import ./monitoring.nix { inherit (cfg) appsDomain nodeIP; };
        } // lib.mapAttrs' (name: f: lib.nameValuePair "amp-apps-${name}" { source = platform f; }) platformFiles;
        extraFlags = [
          # The API also accepts the Amp ID tokens orbs mint (platform/amp-auth.yaml).
          "--kube-apiserver-arg=authentication-config=/etc/rancher/k3s/amp-auth.yaml"
          # Namespace annotations put the apps platform's pods on the apps machine
          # (platform/*.yaml). NodeRestriction is K3s's own default, which this flag replaces.
          "--kube-apiserver-arg=enable-admission-plugins=NodeRestriction,PodNodeSelector,PodTolerationRestriction"
        ] ++ lib.optional cfg.monitoring.enable
          # Effective pod requests include native sidecars and init containers. The scheduler
          # authenticates scrapes; only pod interfaces are trusted by the firewall, not the LAN.
          "--kube-scheduler-arg=bind-address=${cfg.nodeIP}";
      };
      environment.etc."rancher/k3s/amp-auth.yaml" = {
        source = ./platform/amp-auth.yaml;
        mode = "0600";
      };
      systemd.services.k3s.restartTriggers = [ ./platform/amp-auth.yaml ];
      # The manifests are symlinks that tmpfiles creates only at boot or on a switch, and never
      # removes. Before K3s starts, drop this module's links, so a renamed or dropped manifest
      # leaves no stale or dangling one (a dangling link stops K3s applying any manifest), and
      # create the current ones, also after a reset of /var/lib/rancher.
      systemd.services.k3s.serviceConfig.ExecStartPre = [
        # "-": the directory does not exist before K3s's first start.
        "-${pkgs.findutils}/bin/find ${manifestDir} -maxdepth 1 -name 'amp-*' -type l -delete"
        # Exit 65 is a bad line in any tmpfiles config on the system, even outside the prefix;
        # NixOS's own systemd-tmpfiles-setup tolerates it too. A link it cannot create still fails.
        (pkgs.writeShellScript "amp-orbs-manifests" ''
          ${config.systemd.package}/bin/systemd-tmpfiles --create --prefix=${manifestDir} || [ $? = 65 ]
        '')
      ];
      networking.firewall.allowedTCPPorts = [ 6443 ];
      # Garage's image, built here and imported by K3s (garage.nix).
      services.k3s.images = lib.mkIf cfg.snapshots.garage.enable [
        (import ./garage.nix { inherit pkgs; nas = null; s3 = null; }).image
      ];
      # The kubelet mounts the NAS for the backup gateway (backups.nix) and Garage (garage.nix).
      boot.supportedFilesystems = lib.mkIf (cfg.backups.nas != null) [ "nfs" ];

      # A burst machine whose drain finished stays in the cluster as a NotReady node, and an orb
      # paused there keeps its local snapshot on it (atelet's 24 h detach delay). Waking that orb
      # elsewhere then first asks the machine's atelet to give the snapshot up, which hangs until
      # the spawn times out. Once a machine our drain shut down has been NotReady for a while,
      # delete its Node: Substrate then counts the node as gone and restores its orbs from the
      # snapshot store, files only (docs/reference.md, Machine roles). Its next boot registers
      # it again, with its labels and taints, and atelet drops the old local copies.
      systemd.services.amp-orbs-forget-burst = {
        description = "Delete the Node of a burst machine that shut down";
        after = [ "k3s.service" ];
        wantedBy = [ "multi-user.target" ];
        # Seconds NotReady before the Node goes; the VM test shortens it.
        environment.AFTER = lib.mkDefault "300";
        path = [ k3s pkgs.jq ];
        script = ''
          export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
          while :; do
            kubectl get nodes -l amp-orbs/role=burst -o json 2>/dev/null | jq -r --argjson after "$AFTER" '
              .items[]
              | select(.metadata.annotations["amp-orbs/drained-by"] == "shutdown")
              | (.status.conditions[] | select(.type == "Ready")) as $r
              | select($r.status != "True" and now - ($r.lastTransitionTime | fromdateiso8601) >= $after)
              | "\(.metadata.name) \(.metadata.resourceVersion)"' |
              while read -r name version; do
                # Only the Node as read: not one that came back meanwhile.
                printf '{"apiVersion":"v1","kind":"DeleteOptions","preconditions":{"resourceVersion":"%s"}}' "$version" |
                  kubectl delete --raw "/api/v1/nodes/$name" -f - >/dev/null &&
                  echo "deleted node $name, NotReady for $AFTER s after its shutdown drain"
              done
            sleep 30
          done
        '';
        serviceConfig.Restart = "always";
      };

      systemd.tmpfiles.rules = [ "d ${stateDir} 0700 root root -" ];
      systemd.services.amp-orbs-secrets = {
        description = "Secrets for Amp orbs on K3s";
        after = [ "k3s.service" ];
        requires = [ "k3s.service" ];
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = secrets;
          # Its waits for K3s would otherwise hold up nixos-rebuild switch for good.
          TimeoutStartSec = "10min";
        };
      };
    })
  ]);
}
