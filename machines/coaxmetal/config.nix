{
  self,
  lib,
  pkgs,
  ...
}:

{
  imports = [
    ../../configs
    ../../configs/retiolum.nix
    # build farm (configs/nix-farm) as remote builder
    ../../configs/nix-farm/client.nix
    ../../configs/pipewire.nix
    ../../configs/browsers.nix
    ../../configs/network-manager.nix
    ../../configs/syncthing.nix
    ../../configs/games.nix
    ../../configs/steam.nix
    ../../configs/wine.nix
    ../../configs/review.nix
    ../../configs/rad.nix
    ../../configs/crit.nix
    # NixOS tests with containers (checks), built here by the agents
    ../../configs/container-tests.nix
    ../../configs/services/agentd
    ../../configs/monitoring/server.nix
    ./strom.nix
    ../../configs/hermes-agent/bots/slopulus.nix
    ../../configs/hermes-agent/bots/slopulus-voice.nix
    ../../configs/hermes-agent/bots/slopulus-webapp.nix
    ./watch-context.nix
    # Helios voting (vote.lassul.us)
    ./backup.nix
  ];

  system.stateVersion = "24.05";

  nix.settings.trusted-users = [
    "root"
    "lass"
  ];
  # 32 GB RAM: parallel rustc/ld builds (~10 GB each) OOM'd with max-jobs=16
  nix.settings.max-jobs = 4;
  # cores = 0 lets each of those jobs run 16 compilers (a C++ build alone
  # held 7 GB in 16 cc1plus); 4 jobs x 4 cores keeps the CPUs busy.
  nix.settings.cores = 4;
  # Builds run in nix-daemon's cgroup, not in the caller's (agentd, Hermes,
  # deploys): cap them like agentd so they can't take the host down.
  systemd.services.nix-daemon.serviceConfig = {
    MemoryHigh = "35%";
    MemoryMax = "45%";
  };
  # No swap partition and the root is ZFS (no swapfiles, zvol swap can
  # deadlock under memory pressure): compressed swap in RAM gives the
  # kernel room to push out idle pages before it has to kill.
  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = 50;
  };

  services.tor = {
    enable = true;
    client.enable = true;
  };

  documentation.nixos.enable = true;

  environment.systemPackages = [
    pkgs.android-tools
    # atlas' et0, via the limited broadcast (wol's default): it follows the
    # default route, i.e. the wired NIC if connected (metric 100 < wifi 600).
    # Not the directed 10.79.135.255: that goes out of wlp3s0 and the AP
    # does not forward it to the wired LAN
    (pkgs.writeShellApplication {
      name = "wake-atlas";
      runtimeInputs = [ pkgs.wol ];
      text = "wol a8:a1:59:eb:05:c7";
    })
  ];

  # adb/fastboot for the hermes service user, which uaccess (seat only)
  # skips. ID_DEBUG_APPLIANCE is set by systemd's 70-uaccess.rules.
  services.udev.extraRules = ''
    SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ENV{ID_DEBUG_APPLIANCE}=="android", MODE="0660", GROUP="adbusers"
  '';
  users.groups.adbusers = { };
  users.users.hermes.extraGroups = [ "adbusers" ];
  # Shared account for the adb test phone (Mic92 and Hermes). Using one
  # account means one adb server owns the USB device.
  users.users.adb = {
    isNormalUser = true;
    extraGroups = [ "adbusers" ];
    # kartei keeps several keys per user in one string
    openssh.authorizedKeys.keys = lib.splitString "\n" self.inputs.kartei.users.mic92.pubkey ++ [
      self.keys.ssh.hermes_coaxmetal.public
    ];
  };
  # 6.18 has open Bluetooth CVEs (overlays/security/cve-2026-74533.nix)
  # and ZFS blocks a newer kernel
  hardware.bluetooth.enable = false;
}
