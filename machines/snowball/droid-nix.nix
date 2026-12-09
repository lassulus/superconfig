# droid-nix (github:lassulus/droid-nix) configuration of snowball, the
# CarPlay AI box (LAMTTO RC31, Android 13) in the car, flake output
# droidNixConfigurations.snowball. Not a clan machine (see flake.nix). CI
# builds it on aarch64 and pushes it to cache.lassul.us. On the box:
#   droid-nix switch --flake github:lassulus/superconfig#snowball
# sshd (port 8022) starts at boot. adbd runs from boot on TCP 5555 (USB
# debugging on + persist.adb.tcp.port=5555, set once over adb), so
# `adb-up` connects to localhost:5555 after every reboot and network switch.
{
  lib,
  pkgs,
  self,
  ...
}:
{
  environment.packages = with pkgs; [
    procps
    curl
    jq
    htop
    android-tools
    (writeShellApplication {
      name = "adb-up";
      runtimeInputs = [
        android-tools
        nmap
        gnugrep
        coreutils
      ];
      text = builtins.readFile ../massulus/adb-up.sh;
    })
    (writeShellScriptBin "update" ''
      exec droid-nix switch --flake github:lassulus/superconfig#snowball --refresh "$@"
    '')
  ];

  services.sshd.enable = true;
  services.sshd.authorizedKeys = with self.keys.ssh; [
    barnacle.public
    ignavia.public
    yubi_pgp.public
    yubi1.public
    yubi2.public
    solo2.public
    phonetpm_massulus.public
  ];

  # CI's builds, see configs/default.nix
  nix.substituters = [ "https://cache.lassul.us" ];
  nix.trustedPublicKeys = [
    (lib.removeSuffix "\n" (
      builtins.readFile (self + "/vars/per-machine/neoprism/nix-cache-signing/key.pub/value")
    ))
  ];
  nix.extraOptions = ''
    experimental-features = nix-command flakes
  '';

  time.timeZone = "Europe/Berlin";
}
