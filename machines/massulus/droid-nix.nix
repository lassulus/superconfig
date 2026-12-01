# droid-nix (github:lassulus/droid-nix) configuration of the phone massulus,
# flake output droidNixConfigurations.massulus. Not a clan machine: flake.nix
# hides this directory from clan, which would otherwise make it a NixOS
# machine. CI builds it on aarch64 and pushes it to cache.lassul.us
# (.github/workflows/ci.yml). On the phone:
#   droid-nix switch --flake github:lassulus/superconfig#massulus
{
  lib,
  pkgs,
  self,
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
    procps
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
    curl
    openssl
    socat
    whois
    iperf3
    jq
    htop
    # web pentesting
    # testssl needs awk
    gawk
    testssl
    nikto
    # terminal of sway's default config, for the desktop
    foot
    android-tools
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

  user.shell = "${self.packages.${pkgs.stdenv.hostPlatform.system}.zsh}/bin/zsh";

  services.pipewire = {
    enable = true;
    package = pkgs.pipewire-phone;
    wireplumber.package = pkgs.wireplumber-phone;
  };

  # `droid-nix-desktop [cmd...]` (headless sway) for the app's
  # "droid-nix desktop" icon
  desktop.enable = true;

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

  android-integration = {
    api.enable = true;
    open.enable = true;
    open-url.enable = true;
    xdg-open.enable = true;
    setup-storage.enable = true;
    wake-lock.enable = true;
    wake-unlock.enable = true;
  };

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
