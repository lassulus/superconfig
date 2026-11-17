# WebDAV for Gadgetbridge's hourly database export from the phone (via
# DAVx5), at https://health.lassul.us/dav/ (proxied by neoprism,
# configs/health-dav-proxy.nix). Each new export is imported into
# VictoriaMetrics.
{
  config,
  lib,
  pkgs,
  self,
  ...
}:
let
  inherit (import ./monitoring/default.nix) ports;
  dir = "/var/lib/health-dav";
in
{
  lass.ports."8097" = "health-dav";
  services.webdav = {
    enable = true;
    settings = {
      address = "0.0.0.0";
      port = config.lass.servicePorts.health-dav;
      prefix = "/dav";
      behindProxy = true;
      directory = dir;
      permissions = "CRUD";
      users = [
        {
          username = "gadgetbridge";
          password = "{env}HEALTH_DAV_PASSWORD";
        }
      ];
    };
    environmentFile = config.secrets.store.health-dav.files.env.path;
  };
  systemd.services.webdav.serviceConfig = {
    StateDirectory = "health-dav";
    StateDirectoryMode = "0750";
  };

  secrets.store.health-dav = {
    files.password = { };
    files.env = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "health-dav";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.openssl
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            openssl rand -hex 16 | tr -d '\n' > "$out/password"
            printf 'HEALTH_DAV_PASSWORD=%s\n' "$(cat "$out/password")" > "$out/env"
          '';
        }
      );
  };

  networking.firewall.interfaces.retiolum.allowedTCPPorts = [ config.lass.servicePorts.health-dav ];

  systemd.services.gadgetbridge-import = {
    description = "Import the Gadgetbridge export into VictoriaMetrics";
    startAt = "hourly";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.escapeShellArgs [
        (lib.getExe self.packages.${pkgs.stdenv.hostPlatform.system}.gadgetbridge-import)
        "--url"
        "http://127.0.0.1:${toString ports.victoriametrics}"
        "--state-dir"
        "%S/gadgetbridge-import"
        dir
      ];
      DynamicUser = true;
      SupplementaryGroups = [ config.services.webdav.group ];
      StateDirectory = "gadgetbridge-import";
    };
  };
  systemd.paths.gadgetbridge-import = {
    wantedBy = [ "paths.target" ];
    pathConfig.PathChanged = dir;
  };
}
