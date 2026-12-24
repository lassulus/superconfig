{ lib, pkgs, ... }:
{
  nix.settings.connect-timeout = 5;

  # Enable flakes
  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
    "impure-derivations"
    "auto-allocate-uids"
  ];

  # use latest nix to hunt all the bugs
  nix.package = pkgs.nixVersions.latest;

  nix.settings.flake-registry = "";

  # The default at 10 is rarely enough.
  nix.settings.log-lines = lib.mkDefault 25;

  # Collect garbage while building once the disk is 88% full, until it is 84%
  # full: before the DiskAlmostFull alert at 90%. nix only takes bytes, so
  # they are computed from the size of the disk when nix-daemon starts.
  nix.extraOptions = "!include /run/nix-min-free.conf";
  systemd.services.nix-daemon.preStart = ''
    read -r used avail < <(df -B1 --output=used,avail /nix/store | tail -n 1)
    size=$((used + avail))
    printf 'min-free = %s\nmax-free = %s\n' $((size * 12 / 100)) $((size * 16 / 100)) > /run/nix-min-free.conf
  '';

  # TODO: cargo culted.
  nix.daemonCPUSchedPolicy = lib.mkDefault "batch";
  nix.daemonIOSchedClass = lib.mkDefault "idle";
  nix.daemonIOSchedPriority = lib.mkDefault 7;

  # Avoid copying unnecessary stuff over SSH
  nix.settings.builders-use-substitutes = true;
}
