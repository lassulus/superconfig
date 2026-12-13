{
  self,
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.lass.hermes.instances.dma;
  vars = config.secrets.store;

  # Telegram user IDs of lass and Domi. Only they may talk to the bot, in DMs
  # and in groups.
  allowedUsers = [
    "162136400" # lassulus
    "184810339" # Domi A.
  ];
  # Chat ID of the Telegram group with lass and Domi. The bot ignores every
  # other group.
  allowedChats = [
    "-1005818367310" # supergroup "dma.lassul.us" (with topics)
  ];
in
{
  imports = [ ../../configs/hermes-agent ];

  # Hermes for administrating the NixOS server dma.lassul.us together with
  # Domi, as a Telegram bot (BotFather token) in a Telegram group with lass
  # and Domi; no Matrix. Unit hermes-dma.service, user and group hermes-dma,
  # state in /var/lib/hermes-dma (module defaults). The default package
  # already ships the "messaging" (python-telegram-bot) and "anthropic"
  # groups; a platform only starts when its credentials are set, so with no
  # MATRIX_* env Matrix stays off.
  lass.hermes.instances.dma = {
    extraPackages = [
      pkgs.git
      pkgs.openssh
      pkgs.gh
      config.nix.package
      pkgs.nixos-anywhere
      pkgs.nixos-rebuild
      # Tangled CLI (PRs/issues on the dma.lassul.us repo); logged in with an
      # app password, credentials in ~/.local/share/tg (state dir, backed up)
      self.packages.${pkgs.stdenv.hostPlatform.system}.tg
    ];

    # The group is one shared admin conversation: lass and Domi talk to the
    # same session instead of one per sender (Hermes' default).
    settings.group_sessions_per_user = false;

    settings.model = {
      provider = "anthropic";
      default = "claude-opus-5-5";
    };

    # The bot gets every group message (BotFather privacy mode is off), so
    # the shared session has the whole conversation. Messages addressed to
    # someone else are answered with the silence marker, which Hermes drops.
    settings.telegram.channel_prompts = lib.genAttrs allowedChats (_: ''
      Every message in this group reaches you, also those not meant for you.
      If a message is addressed to another person (starts with their name or
      @handle, e.g. "Domi: ..." or "@lassulus ...", or is a reply to another
      person's message), take it in as context and answer with exactly
      [SILENT]. Answer everything else.
    '');

    # WordPress of beesmooth.ch (MCP Adapter plugin). Hermes fills in
    # ${BEESMOOTH_WP_AUTH} from its .env when it loads the server.
    settings.mcp_servers.beesmooth = {
      url = "https://beesmooth.ch/wp-json/mcp/mcp-adapter-default-server";
      headers.Authorization = "\${BEESMOOTH_WP_AUTH}";
      timeout = 120;
    };

    environment = {
      TELEGRAM_REQUIRE_MENTION = "false";
      # Platform-wide sender allowlist (DMs and groups). Deliberately no
      # TELEGRAM_GROUP_ALLOWED_CHATS: that would authorize every member of the
      # group, not just lass and Domi.
      TELEGRAM_ALLOWED_USERS = lib.concatStringsSep "," allowedUsers;
      # Groups the bot responds in at all; others only in guest mode, which
      # stays off.
      TELEGRAM_ALLOWED_CHATS = lib.concatStringsSep "," allowedChats;
    };

    # The activation script (root) copies these into $HERMES_HOME/.env, so
    # hermes-dma shares hermes-brockman's model token.
    environmentFiles = [
      vars.hermes-dma-telegram.files."telegram.env".path
      vars.hermes-brockman-model.files.env.path
      vars.hermes-dma-beesmooth.files.env.path
    ];
  };

  # The agent's own credentials (ssh key for root@dma.lassul.us, gh login,
  # git identity) live in its home, so it can rotate them itself; the backup
  # below keeps them.

  # SQLite files are dumped with .backup instead of copied live.
  lass.backup.state.hermes-dma = {
    folders = [ cfg.stateDir ];
    exclude = [
      "${cfg.stateDir}/.cache"
      "${cfg.stateDir}/.hermes/cache"
      "${cfg.stateDir}/*.db"
      "${cfg.stateDir}/*.db-wal"
      "${cfg.stateDir}/*.db-shm"
    ];
    preBackup = ''
      rm -rf /var/backup/hermes-dma
      cd ${cfg.stateDir}
      ${pkgs.findutils}/bin/find . -name '*.db' -not -path './.cache/*' -not -path './.hermes/cache/*' -type f | while read -r f; do
        mkdir -p "/var/backup/hermes-dma/$(dirname "$f")"
        ${pkgs.sqlite}/bin/sqlite3 -cmd ".timeout 60000" "$f" ".backup '/var/backup/hermes-dma/$f'"
      done
    '';
    # sqlite needs the WAL/shm files next to each database
    readWritePaths = [ cfg.stateDir ];
  };

  secrets.store.hermes-dma-beesmooth = {
    prompts.authorization.description = "Authorization header for the beesmooth.ch WordPress MCP server, e.g. \"Basic <base64 of user:application password>\"";
    files.env = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "hermes-dma-beesmooth";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            echo "BEESMOOTH_WP_AUTH=\"$(cat "$prompts"/authorization)\"" > "$out/env"
          '';
        }
      );
  };

  # The bot token is stored once as a file, as the prompt was persisted.
  secrets.store.hermes-dma-telegram = {
    prompts.bot-token.description = "Telegram bot token (from @BotFather) for hermes-dma";
    files.bot-token = { };
    files."telegram.env" = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "hermes-dma-telegram";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            cat "$prompts/bot-token" > "$out/bot-token"
            echo "TELEGRAM_BOT_TOKEN=$(cat "$prompts"/bot-token)" > "$out/telegram.env"
          '';
        }
      );
  };
}
