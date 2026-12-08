# The one nixpkgs instance per system that this flake builds with, imported
# once with the overlays (overlays/) and the config below. It is the
# perSystem `pkgs` of the packages, checks and devShells, and `nixpkgs.pkgs`
# of every machine (configs/nixpkgs.nix), which therefore must not set nixpkgs.config
# or nixpkgs.overlays themselves.
#
# Exposed as `self.pkgs.<system>`: legacyPackages holds the flake's own
# package sets (llm, skills, bin_shim), which `s` walks for completion.
{
  config,
  inputs,
  lib,
  self,
  withSystem,
  ...
}:
{
  perSystem =
    { system, ... }:
    {
      _module.args.pkgs = import inputs.nixpkgs {
        inherit system;
        overlays = [ self.overlays.default ];
        config.allowUnfree = true;
      };
    };

  flake.pkgs = lib.genAttrs config.systems (system: withSystem system ({ pkgs, ... }: pkgs));
}
