{ pkgs, ... }:

{
  imports = [
    ../../configs
    ../../configs/retiolum.nix
    # build farm (configs/nix-farm): builds for it, uses it as remote builder
    ../../configs/nix-farm/builder.nix
    ../../configs/nix-farm/client.nix
    ../../configs/browsers.nix
    ../../configs/network-manager.nix
    ../../configs/syncthing.nix
    ../../configs/pass.nix
    ../../configs/mail.nix
    # ../../configs/review.nix
    ../../configs/br.nix
  ];

  system.stateVersion = "22.11";

  environment.systemPackages = [
    pkgs.android-tools
  ];

  hardware.bluetooth = {
    enable = true;
    powerOnBoot = true;
  };
  services.pulseaudio.package = pkgs.pulseaudioFull;

  nix.settings.trusted-users = [
    "root"
    "lass"
  ];

  services.tor = {
    enable = true;
    client.enable = true;
  };

  documentation.nixos.enable = true;
  boot.binfmt.emulatedSystems = [
    "aarch64-linux"
  ];

  boot.tmp.cleanOnBoot = true;
  programs.noisetorch.enable = true;
}
