# Tests as a separate flake so the module's flake keeps no inputs. The cluster and shutdown
# tests need KVM; monitoring does not. Run all with `nix flake check ./tests`, or just one with
# `nix build -L ./tests#checks.x86_64-linux.cluster`
# (outside a git checkout: 'path:.?dir=tests#checks.x86_64-linux.cluster').
{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

  outputs = { nixpkgs, ... }:
    let pkgs = nixpkgs.legacyPackages.x86_64-linux; in {
      checks.x86_64-linux = {
        cluster = import ./cluster.nix { inherit pkgs; };
        shutdown-drain = import ./shutdown-drain.nix { inherit pkgs; };
        monitoring = import ./monitoring.nix { inherit pkgs; };
      };
    };
}
