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
    # build farm (configs/nix-farm): builds aarch64-darwin, and aarch64-linux
    # in nix.linux-builder
    ../../configs/nix-farm/builder-darwin.nix
    # builds aarch64-darwin for Mic92's CI (tribuchet hub on eve)
    ../../configs/nix-farm/tribuchet-worker.nix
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

  # aarch64-linux: a NixOS VM (QEMU with HVF) that the nix-daemon hands those
  # builds to. Not barnacle's nix-rosetta-builder: it always offers
  # x86_64-linux too, which the farm's x86 builders cover. Of the 16 GB and 8
  # cores, 8 GiB and 4 cores go to the VM, 8 GiB stay with macOS and the
  # darwin builds (6 GiB ran out compiling continuum's lib and its tests). Disk: 80 GiB at most (qcow2, grows on use) of 191 GiB free.
  # The guest's NixOS is nixpkgs' darwin.linux-builder unchanged (these are
  # QEMU settings), so it is substituted from cache.nixos.org.
  nix.linux-builder = {
    enable = true;
    # no nested virtualisation on the M1: no kvm, no NixOS VM tests
    supportedFeatures = [
      "benchmark"
      "big-parallel"
    ];
    config.virtualisation = {
      cores = 4;
      darwin-builder.memorySize = 8 * 1024;
      darwin-builder.diskSize = 80 * 1024;
    };
  };

  # The farm builds PR rounds here and pushes every output to cache.lassul.us:
  # the sandbox is the trust boundary. true, not relaxed: relaxed builds
  # __noChroot derivations unsandboxed; true refuses them (and a drv's own
  # sandboxProfile, a few nixpkgs packages), sandbox-fallback stays false
  # (nix-darwin). Sandboxed darwin builds only see the impure host paths
  # listed here, empty by default: what nixpkgs' darwin stdenv
  # (commonImpureHostDeps, make-derivation.nix) and its packages
  # (__propagatedImpureHostDeps) ask for.
  nix.settings.sandbox = true;
  nix.settings.allowed-impure-host-deps = [
    "/bin/sh"
    "/usr/lib/libSystem.B.dylib"
    "/usr/lib/system/libunc.dylib"
    "/usr/lib/libc.dylib"
    "/dev/zero"
    "/dev/random"
    "/dev/urandom"
  ];
  # Only aarch64-darwin natively (the VM's aarch64-linux goes through
  # nix.buildMachines): Nix adds x86_64-darwin to its default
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
