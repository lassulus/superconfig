{
  lib,
  pkgs,
  self,
  ...
}:
# The Mac mini: an always-on builder, no desktop use of its own (dbalan
# gets Screen Sharing, ./remote-desktop.nix). pmset (sleep 0,
# disksleep 0, autorestart 1) was set by hand.
{
  imports = [
    # the flake's nixpkgs instance, shared with the other machines
    ../../configs/nixpkgs.nix
    ../../configs/retiolum-darwin.nix
    # build farm (configs/nix-farm): builds aarch64-darwin
    ../../configs/nix-farm/builder-darwin.nix
    # builds aarch64-darwin for Mic92's CI (tribuchet hub on eve)
    ../../configs/nix-farm/tribuchet-worker.nix
    # Screen Sharing for dbalan
    ./remote-desktop.nix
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

  # No build sandbox (Mic92's advice for tribuchet, whose tests run
  # /usr/bin/perl, which the sandbox denies). Builds from the farm (PR rounds
  # included, pushed to cache.lassul.us) and from Mic92's tribuchet hub run
  # unconfined as the build users.
  nix.settings.sandbox = false;
  # Only aarch64-darwin: Nix adds x86_64-darwin to its default
  # extra-platforms when Rosetta 2 is installed, and nix-grpc-daemon offers
  # the farm its nix.conf's system and extra-platforms.
  nix.settings.extra-platforms = [ ];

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
