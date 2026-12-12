{ pkgs, self, ... }:
{
  user.shell = "${self.packages.${pkgs.stdenv.hostPlatform.system}.zsh}/bin/zsh";
}
