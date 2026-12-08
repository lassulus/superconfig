# mautrix-discord (configs/services/matrix/bridges/mautrix-discord.nix) links
# libolm 3.2.16, which nixpkgs marks insecure, and unlike the bridgev2
# bridges its package has no goolm option.
_final: prev: {
  olm = import ../../lib/secureify.nix { inherit (prev) lib; } prev.olm;
}
