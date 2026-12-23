{
  self,
  config,
  lib,
  pkgs,
  ...
}:
let
  appservices = config.lass.matrix-appservices;
  appservice = appservices.bridges.threema;
  # matrix-threema-bridge, see appservices.nix
  name = appservice.service;
  dataDir = "/var/lib/${name}";
  # per Threema login: the linked device's key storage and its SQLite
  # databases (encrypted with the key storage password below)
  profilesDir = "${dataDir}/profiles";
  package = self.packages.${pkgs.stdenv.hostPlatform.system}.matrix-threema-bridge;

  # no nixpkgs module; the schema is apps/bridge/src/config.ts. Logins go
  # through the bot: DM @threemabot, `!threema pair`, scan the QR code under
  # Threema > Settings > Linked Devices.
  settings = {
    homeserver = {
      address = appservices.homeserver;
      domain = "lassul.us";
    };
    appservice = {
      inherit (appservice) address port;
      hostname = "0.0.0.0";
      # written from the shared tokens below, the same one Synapse loads
      registration = "${dataDir}/registration.yaml";
      id = "threema";
      sender_localpart = "threemabot";
    };
    database = {
      type = "postgres";
      uri = "postgresql:///${name}?host=/run/postgresql";
    };
    bridge = {
      username_template = "threema_{{.Identity}}";
      displayname_template = "{{.Name}} (Threema)";
      command_prefix = "!threema";
      allowed_users = [ "@*:lassul.us" ];
      management_room_text.welcome = "Hello! I'm the Threema bridge bot. Send !threema help to get started.";
    };
    # the package bundles the Threema Desktop runtime for live only
    threema.environment = "live";
    spaces.enabled = true;
    double_puppet.enabled = true;
    profiles_dir = profilesDir;
    logging = {
      level = "info";
      format = "json";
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
    description = "${name}, a Matrix-Threema puppeting bridge";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];

    # the secrets go into the config only at runtime: the appservice tokens
    # Synapse has in its registration (./appservices.nix) and the double
    # puppet token. The registration is ours, not the bridge's
    # --generate-registration.
    preStart = ''
      ${appservice.writeRegistration} "$CREDENTIALS_DIRECTORY/appservice" ${settings.appservice.registration}
      set -a
      . "$CREDENTIALS_DIRECTORY/appservice"
      DOUBLEPUPPET_AS_TOKEN=$(. "$CREDENTIALS_DIRECTORY/doublepuppet" && echo "$AS_TOKEN")
      set +a
      umask 077
      ${lib.getExe pkgs.jq} '
        .appservice.as_token = env.AS_TOKEN
        | .appservice.hs_token = env.HS_TOKEN
        | .double_puppet.as_token = env.DOUBLEPUPPET_AS_TOKEN
      ' ${configTemplate} > ${dataDir}/config.json
      mkdir -p ${profilesDir}
    '';

    # THREEMA_KEY_STORAGE_PASSWORD, read from the environment only
    script = ''
      set -a
      . "$CREDENTIALS_DIRECTORY/threema"
      set +a
      exec ${lib.getExe package}
    '';

    environment.BRIDGE_CONFIG = "${dataDir}/config.json";

    serviceConfig = {
      User = name;
      Group = name;
      StateDirectory = name;
      WorkingDirectory = dataDir;
      LoadCredential = [
        "appservice:${appservice.tokens}"
        "doublepuppet:${appservices.doublepuppet.tokens}"
        "threema:${config.secrets.store.${name}.files.env.path}"
      ];
      Restart = "on-failure";
      RestartSec = "30s";
      UMask = "0027";
      # no MemoryDenyWriteExecute: V8's JIT and the libthreema WASM need
      # writable executable memory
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

  # Portal mappings and logins in postgres; the profiles are the linked
  # devices themselves: losing them means pairing every account again.
  # borg reads the profiles' SQLite files while the bridge runs.
  lass.backup.state.${name} = {
    folders = [ profilesDir ];
    preBackup = ''
      mkdir -p /var/backup/postgresql
      ${pkgs.sudo}/bin/sudo -u postgres ${config.services.postgresql.package}/bin/pg_dump \
        ${name} | ${pkgs.gzip}/bin/gzip > /var/backup/postgresql/${name}.sql.gz
    '';
  };

  # Encrypts every profile's key storage. It must never change once an
  # account is paired: the profiles (and their backups) can't be opened
  # without the password they were created with.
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
            printf 'THREEMA_KEY_STORAGE_PASSWORD=%s\n' "$(pwgen -s 64 1)" > "$out"/env
          '';
        }
      );
  };
}
