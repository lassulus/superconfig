{ lib }:
/**
  Strip a derivation's `meta.knownVulnerabilities`, so the nixpkgs
  insecure-package check accepts it.

  For one insecure package, wrapped where it is used instead of permitting
  it for the whole nixpkgs instance.

  # Example

  ```nix
  # configs/services/matrix/bridges/mautrix-discord.nix
  services.mautrix-discord.package = pkgs.mautrix-discord.override {
    olm = self.lib.secureify pkgs.olm;
  };
  ```
*/
drv:
if !lib.isDerivation drv then
  drv
else
  drv.overrideAttrs (old: {
    meta = (old.meta or { }) // {
      knownVulnerabilities = [ ];
    };
  })
