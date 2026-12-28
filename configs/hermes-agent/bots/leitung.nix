{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.lass.hermes.instances.leitung;
  vars = config.secrets.store;
  room = "!7gfRKeCgb_5e0eBVVXhVl6QZZrXKcK_D6Oo5ME-D3kU"; # leitung
in
{
  imports = [ ./.. ];

  # Shared Hermes for the leitung room, reachable over Matrix as
  # @hermes-leitung:lassul.us. Unit hermes-leitung.service, user and group
  # hermes-leitung, state in /var/lib/hermes-leitung (module defaults).
  lass.hermes.instances.leitung = {
    extraPackages = [
      pkgs.git
      pkgs.openssh
      config.nix.package
    ];

    initialSettings.model = {
      provider = "anthropic";
      default = "claude-opus-5-6";
    };

    # The room is one shared conversation instead of one session per sender.
    initialSettings.group_sessions_per_user = false;

    # No command approval prompts: everyone in the room could answer them.
    # Secret redaction stays on.
    initialSettings.approvals.mode = "off";

    # Also gates invites and DMs.
    initialSettings.matrix.allowed_users = [ "@lassulus:lassul.us" ];

    # Everyone in the room may talk to the bot.
    initialSettings.platforms.matrix.group_allowed_chats = [ room ];

    # The bot reads every room message (no mention needed), so the shared
    # session has the whole conversation. Messages meant for someone else are
    # answered with the silence marker, which Hermes drops with allow_silence
    # (without it, it posts a notice instead).
    initialSettings.platforms.matrix.allow_silence = true;
    initialSettings.matrix.require_mention = false;
    initialSettings.matrix.channel_prompts.${room} = ''
      Every message in this room reaches you, also those not meant for you.
      If a message is addressed to another person (starts with their name,
      mentions only them, or replies to another person's message) or is just
      people talking among themselves, take it in as context and answer with
      exactly [SILENT]. Answer messages meant for you or the room as a whole.
    '';

    # Answer in the room, not in a new thread per message.
    initialSettings.matrix.auto_thread = false;

    environment = {
      MATRIX_HOMESERVER = "https://matrix.lassul.us";
      MATRIX_USER_ID = "@hermes-leitung:lassul.us";
      MATRIX_E2EE_MODE = "optional";
      MATRIX_RECOVERY_KEY_OUTPUT_FILE = "${cfg.stateDir}/.hermes/matrix-recovery-key";
    };

    # hermes-leitung shares hermes-brockman's model token.
    environmentFiles = [
      vars.hermes-leitung-matrix.files."matrix.env".path
      vars.hermes-brockman-model.files.env.path
    ];
  };

  # SQLite files are dumped with .backup instead of copied live.
  lass.backup.state.hermes-leitung = {
    folders = [ cfg.stateDir ];
    exclude = [
      "${cfg.stateDir}/.cache"
      "${cfg.stateDir}/.hermes/cache"
      "${cfg.stateDir}/*.db"
      "${cfg.stateDir}/*.db-wal"
      "${cfg.stateDir}/*.db-shm"
    ];
    preBackup = ''
      rm -rf /var/backup/hermes-leitung
      cd ${cfg.stateDir}
      ${pkgs.findutils}/bin/find . -name '*.db' -not -path './.cache/*' -not -path './.hermes/cache/*' -type f | while read -r f; do
        mkdir -p "/var/backup/hermes-leitung/$(dirname "$f")"
        # a *.db that is no SQLite database (e.g. a Windows Thumbs.db) is copied as is
        if [ "$(head -c 15 "$f" | tr -d '\0')" = "SQLite format 3" ]; then
          ${pkgs.sqlite}/bin/sqlite3 -cmd ".timeout 60000" "$f" ".backup '/var/backup/hermes-leitung/$f'"
        else
          cp "$f" "/var/backup/hermes-leitung/$f"
        fi
      done
    '';
    # sqlite needs the WAL/shm files next to each database
    readWritePaths = [ cfg.stateDir ];
  };

  secrets.store.hermes-leitung-matrix = {
    prompts.matrix-access-token.description = "Matrix access token for @hermes-leitung:lassul.us";
    files."matrix.env" = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "hermes-leitung-matrix";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            echo "MATRIX_ACCESS_TOKEN=$(cat "$prompts"/matrix-access-token)" > "$out/matrix.env"
          '';
        }
      );
  };
}
