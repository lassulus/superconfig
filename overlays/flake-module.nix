# The overlays of the flake's nixpkgs instance (self.pkgs, ../nixpkgs.nix):
# security fixes (./security) and build fixes (./fixes), see AGENTS.md.
{ lib, self, ... }:
{
  flake.overlays = {
    security = import ./security;
    fixes = import ./fixes;
    # security last, so its fixes patch the packages as built after ./fixes
    default = lib.composeManyExtensions [
      self.overlays.fixes
      self.overlays.security
    ];
  };

  perSystem =
    { pkgs, ... }:
    {
      # The overlays assert what they expect from nixpkgs (e.g. the version
      # they patch), so they stop the evaluation once nixpkgs has the fix.
      # This evaluates every attribute they set, also those no machine uses.
      checks = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        overlay-tripwires = pkgs.writeText "overlay-tripwires" (
          lib.concatMapStrings (name: builtins.seq pkgs.${name} "${name}\n") (
            builtins.attrNames (self.overlays.default pkgs pkgs)
          )
        );
      };
    };
}
