{
  imports = [
    ../../configs
    ../../configs/retiolum.nix
  ];

  system.stateVersion = "26.05";

  # wifi only, later: iwd keeps the networks it joined in /var/lib/iwd
  # (stateful, not in vars); networkd's 99-wireless-client-dhcp does DHCP
  networking.wireless.iwd.enable = true;
  # 2.4 GHz only: at its spot hoelle's 5 GHz was -82 dBm with 40% loss,
  # 2.4 GHz -72 dBm without loss
  networking.wireless.iwd.settings.Rank.BandModifier5GHz = 0.0;
}
