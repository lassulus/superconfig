# droid-nix (github:lassulus/droid-nix) configuration of thorulus, the
# AYN Thor handheld (Android 13), flake output
# droidNixConfigurations.thorulus. Not a clan machine (see flake.nix). CI
# builds it on aarch64 and pushes it to cache.lassul.us. On the device:
#   droid-nix switch --flake github:lassulus/superconfig#thorulus
# sshd (port 8022) starts at boot. adbd runs from boot on TCP 5555 (USB
# debugging on + persist.adb.tcp.port=5555, set once over adb), so
# `adb connect localhost:5555` works after every reboot and network switch.
{
  pkgs,
  self,
  ...
}:
{
  environment.packages = with pkgs; [
    (writeShellScriptBin "update" ''
      exec droid-nix switch --flake github:lassulus/superconfig#thorulus --refresh "$@"
    '')
  ];

  # on top of the shared keys in configs/droid-nix/ssh.nix
  services.sshd.authorizedKeys = with self.keys.ssh; [
    # Hermes of the c3gsm Matrix room (hermes-c3gsm on styx)
    hermes_c3gsm.public
  ];
}
