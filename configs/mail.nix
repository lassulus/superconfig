{ self, pkgs, ... }:
{
  environment.systemPackages = [
    self.packages.${pkgs.stdenv.hostPlatform.system}.notmuch
    self.packages.${pkgs.stdenv.hostPlatform.system}.mutt
    pkgs.muchsync
  ];
}
