{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.lass.hermes.instances.sydney;
  vars = config.secrets.store;
  port = config.lass.servicePorts.signal-cli-sydney;
  # signal-cli's default data dir for a user with HOME=stateDir, so a plain
  # `signal-cli` run as hermes-sydney finds the same account.
  signalDir = "${cfg.stateDir}/.local/share/signal-cli";

  # Signal group IDs (base64, as signal-cli's listGroups prints them) the bot
  # answers in; every member of these groups may instruct it. Empty: the bot
  # answers nobody.
  allowedGroups = [
    "wMEByc7KMrP1QnlLHj7FdEBaHReat9EfSjOCGeSbTUw=" # "Sydney"
  ];
in
{
  imports = [ ./.. ];

  lass.ports."8092" = "signal-cli-sydney";

  # Hermes for a Signal group, on its own Signal account (own phone number)
  # through a signal-cli daemon (below); no Matrix, no Telegram. Unit
  # hermes-sydney.service, user and group hermes-sydney, state in
  # /var/lib/hermes-sydney (module defaults). It holds none of our keys: its
  # only secret here is its Signal number. The model login is Hermes' own
  # Anthropic OAuth (`hermes auth add anthropic --type oauth` as hermes-sydney),
  # kept in the state dir, so no token has to exist before a deploy.
  lass.hermes.instances.sydney = {
    # registration and one-off account steps as hermes-sydney
    extraPackages = [ pkgs.signal-cli ];

    # The group is one shared conversation, not one session per sender.
    settings.group_sessions_per_user = false;

    # No command approval prompts: nobody in the group can judge them.
    settings.approvals.mode = "off";

    settings.model = {
      provider = "anthropic";
      default = "claude-opus-5-5";
    };

    settings.platforms.signal = {
      # The gateway's own sender check does not read
      # SIGNAL_GROUP_ALLOWED_USERS: this chat allowlist authorizes every
      # member of these groups (chat ids are "group:<id>").
      group_allowed_chats = map (id: "group:${id}") allowedGroups;
      # No SIGNAL_ALLOWED_USERS: every DM is denied; without this a stranger's
      # DM would get a pairing code instead of silence.
      unauthorized_dm_behavior = "ignore";
    };

    environment = {
      SIGNAL_HTTP_URL = "http://127.0.0.1:${toString port}";
      # Groups the adapter passes on at all; empty = none.
      SIGNAL_GROUP_ALLOWED_USERS = lib.concatStringsSep "," allowedGroups;
      # People talk to each other there: only messages that @mention the bot.
      SIGNAL_REQUIRE_MENTION = "true";
    };

    environmentFiles = [
      vars.hermes-sydney-signal.files."signal.env".path
    ];
  };

  # Runs as the bot's user with its data in the bot's state dir, so the bot
  # can use signal-cli itself and the backup below covers the account.
  systemd.services.signal-cli-sydney = {
    description = "signal-cli daemon for hermes-sydney";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    # skipped until the number is registered (`signal-cli register`), instead
    # of failing and restarting every 10 s
    unitConfig.ConditionPathExists = "${signalDir}/data/accounts.json";
    serviceConfig = {
      ExecStart = "${lib.getExe pkgs.signal-cli} --config ${signalDir} -a \${SIGNAL_ACCOUNT} daemon --http 127.0.0.1:${toString port}";
      # SIGNAL_ACCOUNT, read by systemd as root
      EnvironmentFile = vars.hermes-sydney-signal.files."signal.env".path;
      User = cfg.user;
      Group = cfg.group;
      UMask = "0077";
      Restart = "on-failure";
      RestartSec = 10;
      # signalDir only exists after the first `signal-cli register`; a
      # missing ReadWritePaths entry fails the unit before it runs.
      ReadWritePaths = [ cfg.stateDir ];
      CapabilityBoundingSet = "";
      NoNewPrivileges = true;
      PrivateDevices = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictAddressFamilies = [
        "AF_UNIX"
        "AF_INET"
        "AF_INET6"
      ];
      RestrictNamespaces = true;
      LockPersonality = true;
      SystemCallArchitectures = "native";
    };
  };

  systemd.services.hermes-sydney = {
    wants = [ "signal-cli-sydney.service" ];
    after = [ "signal-cli-sydney.service" ];
  };

  # SQLite files (signal-cli's account.db too) are dumped with .backup
  # instead of copied live.
  lass.backup.state.hermes-sydney = {
    folders = [ cfg.stateDir ];
    exclude = [
      "${cfg.stateDir}/.cache"
      "${cfg.stateDir}/.hermes/cache"
      "${cfg.stateDir}/*.db"
      "${cfg.stateDir}/*.db-wal"
      "${cfg.stateDir}/*.db-shm"
    ];
    preBackup = ''
      rm -rf /var/backup/hermes-sydney
      cd ${cfg.stateDir}
      ${pkgs.findutils}/bin/find . -name '*.db' -not -path './.cache/*' -not -path './.hermes/cache/*' -type f | while read -r f; do
        mkdir -p "/var/backup/hermes-sydney/$(dirname "$f")"
        ${pkgs.sqlite}/bin/sqlite3 -cmd ".timeout 60000" "$f" ".backup '/var/backup/hermes-sydney/$f'"
      done
    '';
    # sqlite needs the WAL/shm files next to each database
    readWritePaths = [ cfg.stateDir ];
  };

  # The bot's Signal number stays out of the repo.
  secrets.store.hermes-sydney-signal = {
    prompts.number.description = "Signal phone number of hermes-sydney (E.164, e.g. +4915...)";
    files."signal.env" = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "hermes-sydney-signal";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            echo "SIGNAL_ACCOUNT=$(cat "$prompts"/number)" > "$out/signal.env"
          '';
        }
      );
  };
}
