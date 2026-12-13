{
  config,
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

  # OpenWebRX+ web SDR for the RTL-SDR stick, settings and users in its state directory
  services.openwebrx.enable = true;
  services.openwebrx.package = self.packages.${pkgs.stdenv.hostPlatform.system}.openwebrx-plus;
  # the rtl-sdr udev rules give the stick to plugdev
  systemd.services.openwebrx.serviceConfig.SupplementaryGroups = [ "plugdev" ];
  # openwebrx's built-in port
  lass.ports."8073" = "openwebrx";
  networking.firewall.interfaces.retiolum.allowedTCPPorts = [ config.lass.servicePorts.openwebrx ];
  # DynamicUser keeps StateDirectory under /var/lib/private
  lass.backup.state.openwebrx.folders = [ "/var/lib/private/openwebrx" ];
}
