# droid-nix (github:lassulus/droid-nix) configuration of snowball, the
# CarPlay AI box (LAMTTO RC31, Android 13) in the car, flake output
# droidNixConfigurations.snowball. Not a clan machine (see flake.nix). CI
# builds it on aarch64 and pushes it to cache.lassul.us. On the box:
#   droid-nix switch --flake github:lassulus/superconfig#snowball
# sshd (port 8022) starts at boot. adbd runs from boot on TCP 5555 (USB
# debugging on + persist.adb.tcp.port=5555, set once over adb), so
# `adb connect localhost:5555` works after every reboot and network switch.
{
  pkgs,
  ...
}:
{
  environment.packages = with pkgs; [
    (writeShellScriptBin "update" ''
      exec droid-nix switch --flake github:lassulus/superconfig#snowball --refresh "$@"
    '')
  ];
}
