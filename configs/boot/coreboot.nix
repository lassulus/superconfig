{ ... }:

{
  boot = {
    loader.grub.enable = true;
    loader.grub.device = "/dev/sda";
    loader.grub.efiSupport = true;
  };
}
