# droid-nix (github:lassulus/droid-nix) configuration of the phone massulus,
# flake output droidNixConfigurations.massulus. Not a clan machine: flake.nix
# hides this directory from clan, which would otherwise make it a NixOS
# machine. nixbot builds it (checks droid-massulus) and pushes it to
# cache.lassul.us. On the phone:
#   droid-nix switch --flake github:lassulus/superconfig#massulus
{
  config,
  lib,
  pkgs,
  ...
}:
{
  environment.packages = with pkgs; [
    nvi
    git-phone
    libarchive
    gnugrep
    gnused
    findutils
    mpv-phone
    # unprivileged ICMP sockets work in the app, no setuid needed
    iputils
    # debugging; no raw sockets or netlink in an app, so no tcpdump, ip,
    # ss, mtr (nmap does connect scans)
    nmap
    traceroute
    strace
    dnsutils
    lsof
    netcat-openbsd
    openssl
    socat
    whois
    iperf3
    # web pentesting
    # testssl needs awk
    gawk
    testssl
    nikto
    # terminal of sway's default config, for the desktop
    foot
    (writeShellApplication {
      name = "adb-up";
      runtimeInputs = [
        android-tools
        nmap
        gnugrep
        coreutils
      ];
      text = builtins.readFile ./adb-up.sh;
    })
    (writeShellScriptBin "update" ''
      exec droid-nix switch --flake github:lassulus/superconfig#massulus --refresh "$@"
    '')
  ];

  services.pipewire = {
    enable = true;
    package = pkgs.pipewire-phone;
    wireplumber.package = pkgs.wireplumber-phone;
  };

  # `droid-nix-desktop [cmd...]` (headless sway) for the app's
  # "droid-nix desktop" icon
  desktop.enable = true;

  android-integration = {
    api.enable = true;
    open.enable = true;
    open-url.enable = true;
    xdg-open.enable = true;
    setup-storage.enable = true;
    wake-lock.enable = true;
    wake-unlock.enable = true;
    bluetooth-serial.enable = true;
  };

  # The label printer (Phomemo M220, paired with the phone) on port 9100 for
  # retiolum, see tools/label. Once it listens, further starts fail to bind.
  # -t: seconds the printer has for the rest of a job after its last byte.
  environment.loginHook =
    lib.concatMapStrings
      (listen: ''
        ${pkgs.util-linux}/bin/setsid --fork ${lib.getExe pkgs.socat} -t 10 \
          ${listen},fork,reuseaddr \
          EXEC:"${config.user.home}/.nix-profile/bin/droid-nix-bluetooth-serial 6C\:F9\:65\:F8\:A9\:44",stderr \
          </dev/null >/dev/null 2>&1 || true
      '')
      [
        "TCP4-LISTEN:9100,range=10.243.0.0/16"
        "TCP6-LISTEN:9100,ipv6only,range=[42::]/16"
      ];
}
