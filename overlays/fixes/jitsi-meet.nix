# jitsi-meet (configs/services/coms/jitsi.nix) is marked insecure in nixpkgs
# for the libolm it bundles.
_final: prev: {
  jitsi-meet = import ../../lib/secureify.nix { inherit (prev) lib; } prev.jitsi-meet;
}
