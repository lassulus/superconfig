{
  imports = [
    ../../configs
    ../../configs/retiolum.nix
  ];

  system.stateVersion = "26.05";

  # wifi only, later: iwd keeps the networks it joined in /var/lib/iwd
  # (stateful, not in vars); networkd's 99-wireless-client-dhcp does DHCP
  networking.wireless.iwd.enable = true;
}
