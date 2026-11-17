{
  config,
  lib,
  ...
}:
let

  shares = {
    "/home/lass/sync" = [
      "green"
      "coaxmetal"
      "ignavia"
    ]; # TODO add aergia
    "/home/lass/tmp/the_playlist" = [
      "radio"
    ];
    "/home/lass/decsync" = [
      "green"
      "massulus"
      "massulus2"
    ];
  };

  machine_peers = lib.foldr (
    host: acc:
    let
      pub = ../vars/per-machine/${host}/syncthing/syncthing.pub/value;
    in
    if builtins.pathExists pub then
      acc
      // {
        ${host}.id = lib.removeSuffix "\n" (builtins.readFile pub);
      }
    else
      acc
  ) { } (lib.attrNames (builtins.readDir ../machines));

  all_peers = machine_peers // {
    "massulus".id = "R2EGJ5S-PQMETUP-C2UGXQG-A6VP7TB-NGSN3MV-C7OGSWT-SZ34L3X-H6IF6AQ";
    "massulus2".id = "OTJBJNO-VHBCVDL-QSELUS7-S6JDMYR-7WLE36A-6XSRSLP-VKYOYJJ-AHFGZAG";
  };

  used_peer_names = lib.unique (
    lib.filter lib.isString (
      lib.flatten (lib.mapAttrsToList (_n: v: v.devices) config.services.syncthing.settings.folders)
    )
  );
  used_peers = lib.filterAttrs (n: _v: lib.elem n used_peer_names) all_peers;
in
{
  lass.ports = {
    "8384" = "syncthing-gui";
    "21027" = "syncthing-discovery";
    "22000" = "syncthing";
  };

  services.syncthing = {
    enable = true;
    group = "syncthing";
    configDir = "/var/lib/syncthing";
    key = config.secrets.store.syncthing.files."syncthing.key".path;
    cert = config.secrets.store.syncthing.files."syncthing.cert".path;
    settings.devices = used_peers;
    settings.folders = lib.mapAttrs (share: devices: {
      enable = lib.elem config.networking.hostName devices;
      path = share;
      ignorePerms = false;
      versioning = {
        type = "trashcan";
        params = {
          cleanoutDays = "30";
        };
      };
      # Filter devices to only include those that exist in all_peers
      devices = lib.filter (device: all_peers ? ${device}) devices;
    }) shares;
    user = "lass";
  };

  secrets.store.syncthing = {
    files."syncthing.key" = { };
    files."syncthing.cert" = { };
    files."syncthing.pub".backend = "in_repo";
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "syncthing";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.gnugrep
            pkgs.syncthing
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            syncthing generate --home "$out"
            mv "$out"/key.pem "$out"/syncthing.key
            mv "$out"/cert.pem "$out"/syncthing.cert
            grep -oP '(?<=<device id=")[^"]+' < "$out"/config.xml | uniq > "$out"/syncthing.pub
          '';
        }
      );
  };

  boot.kernel.sysctl."fs.inotify.max_user_watches" = 524288;
  networking.firewall = {
    allowedTCPPorts = [ config.lass.servicePorts.syncthing ];
    allowedUDPPorts = [ config.lass.servicePorts.syncthing-discovery ];
  };
}
