{ ... }:

{
  imports = [
    ../../configs
    ../../configs/retiolum.nix
    ../../configs/desktops/qtile/nixos.nix
    ../../configs/pipewire.nix
    ../../configs/network-manager.nix
    ../../configs/gg23/audio/room.nix
    ../../configs/rad.nix
    ../../configs/phonetpm-ssh.nix
  ];

  services.logind.settings.Login.HandleLidSwitch = "ignore";
  services.logind.settings.Login.HandleLidSwitchDocked = "ignore";
  nix.settings.trusted-users = [
    "root"
    "lass"
  ];
  system.stateVersion = "22.05";
  hardware.bluetooth.enable = false;
}
