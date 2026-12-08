# The flake's nixpkgs instance with its overlays (../nixpkgs.nix), shared by
# all machines instead of each evaluating its own: nixpkgs.config and
# nixpkgs.overlays go there, not into modules. Imported by configs/default.nix
# and barnacle.
{ config, self, ... }:
{
  nixpkgs.pkgs = self.pkgs.${config.nixpkgs.hostPlatform.system};
}
