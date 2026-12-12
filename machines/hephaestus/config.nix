{
  lib,
  pkgs,
  self,
  ...
}:
# The Mac mini: an always-on builder, no desktop use. pmset (sleep 0,
# disksleep 0, autorestart 1) was set by hand.
{
  imports = [
    # the flake's nixpkgs instance, shared with the other machines
    ../../configs/nixpkgs.nix
    ../../configs/retiolum-darwin.nix
  ];

  # Used for backwards compatibility, please read the changelog before changing.
  # $ darwin-rebuild changelog
  system.stateVersion = 6;
  system.primaryUser = "lassulus";

  nix = {
    package = pkgs.nix;
    settings = {
      extra-experimental-features = [
        "nix-command"
        "flakes"
      ];
      # as on barnacle, the NixOS machines get the same in configs/default.nix
      extra-substituters = [ "https://cache.lassul.us" ];
      extra-trusted-public-keys = [
        (lib.removeSuffix "\n" (
          builtins.readFile (self + "/vars/per-machine/neoprism/nix-cache-signing/key.pub/value")
        ))
      ];
    };
  };

  services.openssh.enable = true;
  users.users.root.openssh.authorizedKeys.keys = [
    self.keys.ssh.barnacle.public
    self.keys.ssh.yubi_pgp.public
    self.keys.ssh.termux_massulus.public
    self.keys.ssh.yubi1.public
    self.keys.ssh.yubi2.public
    self.keys.ssh.solo2.public
    self.keys.ssh.ignavia.public
    self.keys.ssh.phonetpm_massulus.public
    # Hermes (slopulus on coaxmetal) deploys it
    self.keys.ssh.hermes_coaxmetal.public
  ];
}
