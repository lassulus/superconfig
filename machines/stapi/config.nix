{
  config,
  lib,
  pkgs,
  self,
  ...
}:
{
  imports = [
    ../../configs
    ../../configs/retiolum.nix
    ../../configs/rtl-sdr.nix
    ./sdr-sweep.nix
  ];

  system.stateVersion = "26.05";

  # wifi only, later: iwd keeps the networks it joined in /var/lib/iwd
  # (stateful, not in vars); networkd's 99-wireless-client-dhcp does DHCP
  networking.wireless.iwd.enable = true;
  # 2.4 GHz only: at its spot hoelle's 5 GHz was -82 dBm with 40% loss,
  # 2.4 GHz -72 dBm without loss
  networking.wireless.iwd.settings.Rank.BandModifier5GHz = 0.0;

  # SpyServer for SDR++ and other SpyServer clients (tools/rtl-spyserver):
  # several clients at once, each tuned on its own; the stick is open only
  # while a client is connected, sdr-sweep.nix stops it for the sweep
  lass.ports."5555" = "rtl-spyserver";
  networking.firewall.interfaces.retiolum.allowedTCPPorts = [
    config.lass.servicePorts.rtl-spyserver
  ];
  systemd.services.rtl-spyserver = {
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    serviceConfig = {
      ExecStart = "${
        lib.getExe self.packages.${pkgs.stdenv.hostPlatform.system}.rtl-spyserver
      } --listen [::]:${toString config.lass.servicePorts.rtl-spyserver}";
      DynamicUser = true;
      # the rtl-sdr udev rules give the stick to plugdev
      SupplementaryGroups = [ "plugdev" ];
      Restart = "on-failure";
    };
  };
}
