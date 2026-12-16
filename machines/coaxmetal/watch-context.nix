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
      dashboard = 3600;
      calendar = 3600;
      weather = 900;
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
    # Vorlauf of the wood boiler in the Alte Hölle and its change in K/min
    # ("Flori"), from the panels of these titles on the Heizhaus dashboard:
    # their own queries, threshold colours, min/max and unit, so changes in
    # the dashboard reach the watch. Above threshold (°C) the boiler counts
    # as running.
    boiler = {
      grafana = "http://dashboard.sexy";
      dashboard = "lSU6Xy57z";
      vorlauf = "Temperatur Vorlauf";
      flori = "Heizungsvorlauf  ΔT / Δt  [K/min]";
      threshold = 30;
    };
    calendars = [ "https://c-base.org/calendar/exported/c-base-events.ics" ];
    # anywhere else ("plain"): lass's own events of today and the
    # temperature at person.lass's latitude/longitude
    caldav = {
      url = "https://cal.lassul.us/dav/cal/lass%40lassul.us/calendar/";
      user = "lass@lassul.us";
    };
    weather.url = "https://api.open-meteo.com/v1/forecast";
    # vibration alarm of the trip: a push this long before every boarding
    # and getting off, checked every tick_seconds (README.md)
    alarm = {
      lead_seconds = 120;
      tick_seconds = 20;
    };
    # The gg23 lights of the face, the lights app (tools/garmin-face/lights)
    # and GarminHomeAssistant's menu. `entities` switches several as one
    # light: on if any is on, a toggle turns all off or all on.
    lights = [
      {
        entity = "light.l_essen";
        name = "Küche";
      }
      {
        entity = "light.l_wohn";
        name = "Wohnzimmer";
      }
      {
        entity = "light.l_bett";
        name = "Schlafzimmer";
      }
      {
        entity = "light.l_flur";
        name = "Flur";
      }
      {
        entity = "light.l_nass";
        name = "Bad";
      }
      # Aqara T1M, white and RGB channel, no area in HA
      {
        entities = [
          "light.l_wohn_big_white"
          "light.l_wohn_big_rgb"
        ];
        name = "Deckenlicht";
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
        "--caldav-password-file"
        "%d/caldav-password"
        "--agent-token-file"
        "%d/agent-token"
        "--trip-file"
        "%S/watch-context/trip.json"
        "--ntfy-url-file"
        "%d/ntfy-url"
      ];
      LoadCredential = [
        "token:${config.secrets.store.watch-context.files.token.path}"
        "hass-token:${config.secrets.store.watch-context-hass.files.token.path}"
        "caldav-password:${config.secrets.store.watch-context-caldav.files.password.path}"
        "agent-token:${config.secrets.store.watch-context-agent.files.token.path}"
        "ntfy-url:${config.secrets.store.watch-context-ntfy.files.url.path}"
      ];
      DynamicUser = true;
      # the trip agents put (tools/watch-context/README.md) and the alarms
      # sent for it; short-lived, so not in the backup
      StateDirectory = "watch-context";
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

  # Read access to lass's calendar on Stalwart (configs/stalwart).
  secrets.store.watch-context-caldav = {
    prompts.password.description = "calendar-only app password of lass's Stalwart account for watch-context";
    files.password = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "watch-context-caldav";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            tr -d '\n' < "$prompts/password" > "$out/password"
          '';
        }
      );
  };

  # Where the trip's alarms go: ntfy, which Gadgetbridge forwards to the
  # watch. The topic is private, so the whole URL is a secret.
  secrets.store.watch-context-ntfy = {
    prompts.url.description = "ntfy URL with lass's private topic for travel alarms, e.g. https://ntfy.lassul.us/<topic>";
    files.url = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "watch-context-ntfy";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            tr -d '\n' < "$prompts/url" > "$out/url"
          '';
        }
      );
  };

  # The token agents (Hermes, ...) write lass's trip with (PUT /trip,
  # tools/watch-context/README.md). Separate from the watch token: the watch
  # only reads, agents only write the trip.
  secrets.store.watch-context-agent = {
    files.token = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "watch-context-agent";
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
}
