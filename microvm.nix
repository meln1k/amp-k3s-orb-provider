# EXPERIMENTAL. The microvm sandbox class: each orb runs as a Kata 4.3.1 guest on Cloud Hypervisor
# v53.0, driven by Substrate's ateworker-microvm, instead of in gVisor. Amp publishes no
# ateworker-microvm image, so it is built here from the Substrate commit the chart runs. See
# docs/reference.md, "MicroVM orbs".
{ pkgs }:
let
  # The Substrate commit of the chart's ateworker-gvisor (its vcs.revision). Upstream's
  # manifests/ate-install/sandboxconfig-microvm.yaml.tmpl at this commit names the assets below.
  substrate = "c4c6e1b6120eb0fdcd1c07a1a84e4f550e5148cd";

  # Each guest file, by the sha256 the SandboxConfig pins: the fixed-output hash is that digest,
  # so a changed download fails here rather than in atelet.
  kata = "https://github.com/kata-containers/kata-containers/releases/download/4.3.1/kata-static-4.3.1-amd64.tar.zst";
  fromKata = name: path: sha256: pkgs.runCommand "microvm-${name}" {
    nativeBuildInputs = [ pkgs.curl pkgs.zstd pkgs.gnutar ];
    outputHashMode = "flat";
    outputHashAlgo = "sha256";
    outputHash = sha256;
    SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
  } ''
    # The kernel and image are symlinks within their directory, so extract all of it.
    curl -fsSL ${kata} | zstd -dc | tar -x --wildcards '*${dirOf path}/*'
    cp -L ./${path} $out
    chmod 444 $out
  '';
  assets = {
    cloud-hypervisor = pkgs.fetchurl {
      url = "https://github.com/cloud-hypervisor/cloud-hypervisor/releases/download/v53.0/cloud-hypervisor-static";
      sha256 = "448af3d4e59b22c2987f7df94c213ad40fb53a10d437e42b5ee6c4fce7c29ecc";
    };
    virtiofsd = fromKata "virtiofsd" "opt/kata/libexec/virtiofsd" "15b2e72a78cc08a9bd8a6943e89fb69c88cb3cbeb63069efceade835342ac7d4";
    kata-kernel = fromKata "kata-kernel" "opt/kata/share/kata-containers/vmlinux.container" "f87d8359035cb7557b16a319e6431ea09b183e62268aef436bf8dc6530d786b6";
    kata-image = fromKata "kata-image" "opt/kata/share/kata-containers/kata-containers.img" "6770db2cca5710593f27c9ac5e1d9d7aab836422695a5e5c4807496a92a0f24d";
  };
  digest = drv: drv.outputHash or (throw "asset without a fixed hash");
  # Where atelet fetches the assets: in the snapshot gateway's bucket, outside the snapshot
  # location (gs://amp-orbs/orbs/), which the object-store plugin refuses to serve assets from.
  assetKey = drv: "microvm-assets/amd64/${digest drv}";
in
rec {
  # ateworker-microvm built with ko as upstream builds its images; the build is reproducible, so
  # the image digest is fixed too. The result is an OCI layout, tarred deterministically, which
  # nixos.nix imports into containerd on every node.
  workerRepo = "ghcr.io/meln1k/substrate/ateworker-microvm";
  workerDigest = "sha256:32c118fd493c4f1bf1f25ae7ddd71b633e896a3c42aa72b6a0defb7f0e18926f";
  workerImage = "${workerRepo}@${workerDigest}";
  # The tag the tarball names the image with; nixos.nix adds the digest reference.
  workerTag = "${workerRepo}:${builtins.substring 0 12 substrate}";
  workerTarball = pkgs.runCommand "ateworker-microvm-${builtins.substring 0 8 substrate}.tar" {
    nativeBuildInputs = [ pkgs.go pkgs.git pkgs.gnutar pkgs.jq ];
    outputHashMode = "flat";
    outputHash = "sha256-vyjjAsBo3XiNg/srgeE/ge1Mg8R9Ks7NTMi7L8eQmSY=";
    SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
  } ''
    export HOME=$TMPDIR GOPATH=$TMPDIR/go GOCACHE=$TMPDIR/cache GOTOOLCHAIN=go1.27.3 GOFLAGS= GIT_SSL_CAINFO=$SSL_CERT_FILE
    # ko stamps the image's creation time from SOURCE_DATE_EPOCH, which Nix sets to 1980; without
    # it the time is 0, as in an ordinary ko build, and the digest matches one.
    unset SOURCE_DATE_EPOCH
    git init -q src && cd src
    # --no-tags: Go stamps the module version from git, and Substrate's tags would change it.
    git fetch -q --no-tags --depth 1 https://github.com/agent-substrate/substrate ${substrate}
    git checkout -q FETCH_HEAD
    GOBIN=$TMPDIR/bin go install github.com/google/ko@v0.19.1
    KO_DOCKER_REPO=${dirOf workerRepo} $TMPDIR/bin/ko build ./cmd/ateworker-microvm -B \
      --platform=linux/amd64 --push=false --oci-layout-path=$TMPDIR/oci > $TMPDIR/ref
    [ "$(cat $TMPDIR/ref)" = "$TMPDIR/oci@${workerDigest}" ] ||
      { echo "built $(cat $TMPDIR/ref), expected ${workerDigest}" >&2; exit 1; }
    # Name the image in the index, so containerd keeps it under this reference.
    jq '.manifests[0].annotations["org.opencontainers.image.ref.name"] = "${workerTag}"' \
      $TMPDIR/oci/index.json > $TMPDIR/index.json && mv $TMPDIR/index.json $TMPDIR/oci/index.json
    tar -C $TMPDIR/oci --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -cf $out .
  '';

  # The assets, as files under the gateway's data directory: its POSIX backend serves the
  # amp-orbs directory as the bucket, so a file there is an object (versitygw.nix).
  assetFiles = pkgs.lib.mapAttrsToList (_: drv: { key = assetKey drv; source = drv; }) assets;

  sandboxConfig = {
    apiVersion = "ate.dev/v1";
    kind = "SandboxConfig";
    metadata = {
      name = "microvm";
      annotations."sandboxconfig.ate.dev/is-class-default" = "true";
    };
    spec = {
      sandboxClass = "microvm";
      defaultVersion = "v2";
      versions = [{
        name = "v2";
        state = "Enabled";
        assets.amd64 = builtins.mapAttrs (_: drv: { url = "s3://amp-orbs/${assetKey drv}"; sha256 = digest drv; }) assets;
      }];
    };
  };
}
