{ lib, self, ... }:
{
  # CI's builds, see configs/default.nix
  nix.substituters = [ "https://cache.lassul.us" ];
  nix.trustedPublicKeys = [
    (lib.removeSuffix "\n" (
      builtins.readFile (self + "/vars/per-machine/neoprism/nix-cache-signing/key.pub/value")
    ))
  ];
  nix.extraOptions = ''
    experimental-features = nix-command flakes
  '';
}
