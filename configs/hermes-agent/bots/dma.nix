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
  imports = [ ./.. ];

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

    # No command approval prompts (lass): Domi got one for every
    # execute_code script and can't judge them. Secret redaction stays on.
    settings.approvals.mode = "off";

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

    # WordPress sites with the MCP Adapter plugin (beesmooth.ch, ...): one
    # server for all of them, the site is a tool argument. The bot saves each
    # site's application password itself with the add_site tool, in
    # ~/.config/wordpress-mcp/sites.json (state dir, backed up).
    settings.mcp_servers.wordpress = {
      command = lib.getExe self.packages.${pkgs.stdenv.hostPlatform.system}.wordpress-mcp;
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
        # a *.db that is no SQLite database (e.g. a Windows Thumbs.db) is copied as is
        if [ "$(head -c 15 "$f" | tr -d '\0')" = "SQLite format 3" ]; then
          ${pkgs.sqlite}/bin/sqlite3 -cmd ".timeout 60000" "$f" ".backup '/var/backup/hermes-dma/$f'"
        else
          cp "$f" "/var/backup/hermes-dma/$f"
        fi
      done
    '';
    # sqlite needs the WAL/shm files next to each database
    readWritePaths = [ cfg.stateDir ];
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
