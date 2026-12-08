# acheron replaces styx as the gg23 router.
{
  imports = [
    ../../configs
    ../../configs/retiolum.nix
    # build farm (configs/nix-farm): builds for it, uses it as remote builder
    ../../configs/nix-farm/builder.nix
    ../../configs/nix-farm/client.nix
    ../../configs/gg23.nix
    ../../configs/hass
    ../../configs/gg23/audio/hub.nix
    ../../configs/gg23/internet.nix
    ../../configs/gg23/tv-hass.nix
    ./backup.nix
    ../../configs/gg23/wan-failover.nix
    ../../configs/gg23/retiolum-nat-log.nix
  ];

  services.earlyoom.enable = true;

  system.stateVersion = "25.11";
}
