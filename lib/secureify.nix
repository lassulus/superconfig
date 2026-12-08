{ lib }:
/**
  Strip a derivation's `meta.knownVulnerabilities`, so the nixpkgs
  insecure-package check accepts it.

  For one insecure package, instead of listing its exact name and version
  in `permittedInsecurePackages` (nixpkgs.nix), which breaks on every
  version bump.

  # Example

  ```nix
  # overlays/fixes/olm.nix
  final: prev: {
    olm = import ../../lib/secureify.nix { inherit (prev) lib; } prev.olm;
  }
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
