{
  lib,
  pkgs,
  ...
}:

{
  imports = [
    ../../configs
    ../../configs/retiolum.nix
    # build farm (configs/nix-farm): builds for it, uses it as remote builder;
    # no VM tests, the TV box's 4 cores also run the TV and its services
    ../../configs/nix-farm/builder.nix
    ../../configs/nix-farm/no-vm-tests.nix
    ../../configs/services/agentd
    # shared browser sessions (browser.lassul.us through neoprism)
    ../../configs/services/browser-sessions/host.nix
    # gomuks web, a Matrix client (gomuks.lassul.us through neoprism)
    ../../configs/services/gomuks/host.nix
    ../../configs/pipewire.nix
    ../../configs/green-host.nix
    ../../configs/syncthing.nix
    ../../configs/ppp/umts-stick.nix
    ../../configs/gg23/audio/room.nix
    ../../configs/gg23/tv.nix
    ../../configs/monitoring/server.nix
    ../../configs/monitoring/grafana-public.nix
    ../../configs/health-dav.nix
    ../../configs/services/matrix/bridges
    ../../configs/tv-proxy.nix
    # Hermes agent for brockman development with kmein
    ../../configs/hermes-agent/bots/brockman.nix
    # Hermes agent for administrating dma.lassul.us with Domi
    ../../configs/hermes-agent/bots/dma.nix
    # Hermes agent for the c3gsm Matrix room
    ../../configs/hermes-agent/bots/c3gsm.nix
    # its staging instances (*.c3gsm.lassul.us through neoprism)
    ../../configs/services/c3gsm-staging/host.nix
    # Hermes agent that controls the glotz.lassul.us channel
    ../../configs/hermes-agent/bots/glotz.nix
    ./backup.nix
  ];

  environment.systemPackages = with pkgs; [
    wol
    (writers.writeDashBin "wake-alien" ''
      ${wol}/bin/wol -h 10.42.0.255 10:65:30:68:83:a3
    '')
  ];

  # for usb internet
  hardware.usb-modeswitch.enable = true;

  swapDevices = [
    {
      device = "/swapfile";
      size = 8192;
    }
  ];
  services.earlyoom.enable = true;

  # farm builds fill the 232 GB root between GC runs; the builders' 20 GiB
  # (configs/nix-farm/builder.nix) let it sit above the 90% DiskAlmostFull
  # line, so collect garbage while building once less than 30 GiB are free
  nix.settings.min-free = lib.mkForce (30 * 1024 * 1024 * 1024);
}
