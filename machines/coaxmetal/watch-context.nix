# Context of lass's Garmin watch face (tools/garmin-face): GET /context says
# where lass is and what the face's ring shows there, GET /menu is the
# GarminHomeAssistant menu of the gg23 lights (tools/watch-context).
# coaxmetal is the host that reaches both Home Assistant (acheron) and the
# Alte Hölle Grafana over retiolum. Public at https://watch.lassul.us through
# neoprism (configs/watch-context-proxy.nix).
{
  config,
  lib,
  pkgs,
  self,
  ...
}:
let
  port = config.lass.servicePorts.watch-context;
  settings = {
    listen = {
      host = "::";
      inherit port;
    };
    timezone = "Europe/Berlin";
    cache_seconds = {
      hass = 60;
      grafana = 60;
      calendar = 3600;
    };
    hass = {
      url = "http://acheron.r:8123";
      person = "person.lass";
    };
    # state of person.lass (the zone's friendly name, "home" for zone.home)
    # -> mode of the face; every other state is the plain face
    zones = {
      home = "gg23";
      "c-base" = "cbase";
      "Alte Hölle" = "hoelle";
    };
    # Vorlauf of the wood boiler in the Alte Hölle; above threshold (°C) the
    # boiler counts as running. Grafana labels pipeTemperature_back "Vorlauf".
    boiler = {
      grafana = "http://dashboard.sexy";
      datasource = "JMFvYRcnk";
      query = ''from(bucket: "hoelle-monitor") |> range(start: -30m) |> filter(fn: (r) => r._measurement == "HeizhausSensors" and r._field == "pipeTemperature_back") |> last()'';
      threshold = 30;
    };
    calendars = [ "https://c-base.org/calendar/exported/c-base-events.ics" ];
    # label: on the face's ring, name: in GarminHomeAssistant's menu
    lights = [
      {
        entity = "light.l_essen";
        label = "Kü";
        name = "Küche";
      }
      {
        entity = "light.l_wohn";
        label = "Wo";
        name = "Wohnzimmer";
      }
      {
        entity = "light.l_bett";
        label = "Be";
        name = "Schlafzimmer";
      }
      {
        entity = "light.l_flur";
        label = "Fl";
        name = "Flur";
      }
      {
        entity = "light.l_nass";
        label = "Ba";
        name = "Bad";
      }
    ];
  };
in
{
  lass.ports."9122" = "watch-context";

  systemd.services.watch-context = {
    description = "Context of the Garmin watch face";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      ExecStart = lib.escapeShellArgs [
        (lib.getExe self.packages.${pkgs.stdenv.hostPlatform.system}.watch-context)
        "--config"
        (pkgs.writeText "watch-context.json" (builtins.toJSON settings))
        "--token-file"
        "%d/token"
        "--hass-token-file"
        "%d/hass-token"
      ];
      LoadCredential = [
        "token:${config.secrets.store.watch-context.files.token.path}"
        "hass-token:${config.secrets.store.watch-context-hass.files.token.path}"
      ];
      DynamicUser = true;
      Restart = "on-failure";
      CapabilityBoundingSet = "";
      NoNewPrivileges = true;
      PrivateDevices = true;
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
      ];
      RestrictNamespaces = true;
      LockPersonality = true;
      SystemCallArchitectures = "native";
    };
  };

  # Only retiolum, for neoprism's proxy.
  networking.firewall.interfaces.retiolum.allowedTCPPorts = [ port ];

  # The watch token: the face sends it as bearer token, GarminHomeAssistant as
  # X-Watch-Token. tools/garmin-face/build.sh bakes it into both apps, so a
  # new token means building and sideloading them again.
  secrets.store.watch-context = {
    files.token = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "watch-context";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.openssl
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            openssl rand -hex 32 | tr -d '\n' > "$out/token"
          '';
        }
      );
  };

  # Read access to person.lass and the lights; GarminHomeAssistant may get the
  # same token baked in (tools/garmin-face/build.sh --ha-token-file).
  secrets.store.watch-context-hass = {
    prompts.token.description = "Home Assistant long-lived access token for watch-context (HA profile -> Security -> Long-lived access tokens)";
    files.token = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "watch-context-hass";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            tr -d '\n' < "$prompts/token" > "$out/token"
          '';
        }
      );
  };
}
