{
  self,
  config,
  lib,
  pkgs,
  ...
}:
let
  appservices = config.lass.matrix-appservices;
  appservice = appservices.bridges.steam;
  # matrix-steam-bridge, see appservices.nix
  name = appservice.service;
  dataDir = "/var/lib/${name}";
  package = self.packages.${pkgs.stdenv.hostPlatform.system}.matrix-steam-bridge;

  # no nixpkgs module; the bridge fills in every key left out from its
  # example config. Logins go through the bot: `login qr` or `login password`.
  settings = {
    homeserver = {
      address = appservices.homeserver;
      domain = "lassul.us";
    };
    appservice = {
      inherit (appservice) address port;
      hostname = "0.0.0.0";
      id = "steam";
      bot.username = "steambot";
      ephemeral_events = true;
      username_template = "steam_{{.}}";
    };
    database = {
      type = "postgres";
      uri = "postgres:///${name}?host=/run/postgresql";
    };
    # the bridge starts the SteamKit service itself and reaches it on this
    # socket (pkgs/matrix-steam-bridge/steamkit-unix-socket.patch)
    network = {
      steam_bridge_path = "${package.steamkit}/bin";
      steam_bridge_address = "unix:/run/${name}/steamkit.sock";
    };
    matrix = {
      delivery_receipts = false;
      message_status_events = false;
    };
    bridge = {
      personal_filtering_spaces = true;
      permissions = {
        "lassul.us" = "user";
        "@lassulus:lassul.us" = "admin";
      };
    };
    # Synapse has no batch sending, so only forward backfill: recent history
    # of new portals and what was missed while the bridge was down
    backfill = {
      enabled = true;
      max_initial_messages = 50;
      max_catchup_messages = 500;
    };
    encryption = {
      allow = true;
      default = true;
      require = false;
    };
    provisioning.shared_secret = "disable";
    logging = {
      min_level = "info";
      writers = [
        {
          type = "stdout";
          format = "pretty-colored";
        }
      ];
    };
  };
  configTemplate = (pkgs.formats.json { }).generate "${name}-config.json" settings;
in
{
  users.users.${name} = {
    isSystemUser = true;
    group = name;
    home = dataDir;
  };
  users.groups.${name} = { };

  systemd.services.${name} = {
    description = "${name}, a Matrix-Steam puppeting bridge";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];

    # the secrets go into the config only at runtime: the appservice tokens
    # Synapse has in its registration (./appservices.nix), the double puppet
    # token and the pickle key
    preStart = ''
      set -a
      . "$CREDENTIALS_DIRECTORY/appservice"
      . "$CREDENTIALS_DIRECTORY/steam"
      DOUBLEPUPPET_AS_TOKEN=$(. "$CREDENTIALS_DIRECTORY/doublepuppet" && echo "$AS_TOKEN")
      set +a
      umask 077
      ${lib.getExe pkgs.jq} '
        .appservice.as_token = env.AS_TOKEN
        | .appservice.hs_token = env.HS_TOKEN
        | .double_puppet.secrets."lassul.us" = "as_token:" + env.DOUBLEPUPPET_AS_TOKEN
        | .encryption.pickle_key = env.ENCRYPTION_PICKLE_KEY
      ' ${configTemplate} > ${dataDir}/config.json
    '';

    serviceConfig = {
      User = name;
      Group = name;
      StateDirectory = name;
      RuntimeDirectory = name;
      WorkingDirectory = dataDir;
      LoadCredential = [
        "appservice:${appservice.tokens}"
        "doublepuppet:${appservices.doublepuppet.tokens}"
        "steam:${config.secrets.store.${name}.files.env.path}"
      ];
      # --no-update: the config is regenerated on every start anyway
      ExecStart = "${lib.getExe package} --no-update --config ${dataDir}/config.json";
      Restart = "on-failure";
      RestartSec = "30s";
      UMask = "0027";
      # no MemoryDenyWriteExecute: the SteamKit service runs on the .NET JIT
      LockPersonality = true;
      NoNewPrivileges = true;
      PrivateDevices = true;
      PrivateTmp = true;
      PrivateUsers = true;
      ProtectClock = true;
      ProtectControlGroups = true;
      ProtectHome = true;
      ProtectHostname = true;
      ProtectKernelLogs = true;
      ProtectKernelModules = true;
      ProtectKernelTunables = true;
      ProtectSystem = "strict";
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      SystemCallArchitectures = "native";
      SystemCallErrorNumber = "EPERM";
      SystemCallFilter = [ "@system-service" ];
    };
  };

  services.postgresql = {
    ensureDatabases = [ name ];
    ensureUsers = [
      {
        inherit name;
        ensureDBOwnership = true;
      }
    ];
  };

  # portal mappings, logins, tokens: losing them means relogin and every
  # existing Matrix room orphaned
  lass.backup.state.${name}.preBackup = ''
    mkdir -p /var/backup/postgresql
    ${pkgs.sudo}/bin/sudo -u postgres ${config.services.postgresql.package}/bin/pg_dump \
      ${name} | ${pkgs.gzip}/bin/gzip > /var/backup/postgresql/${name}.sql.gz
  '';

  # pickle_key encrypts the bridge's olm account in its database: it has to
  # stay the same for the life of that crypto store
  secrets.store.${name} = {
    files.env = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          inherit name;
          runtimeInputs = [ pkgs.pwgen ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            printf 'ENCRYPTION_PICKLE_KEY=%s\n' "$(pwgen -s 64 1)" > "$out"/env
          '';
        }
      );
  };
}
