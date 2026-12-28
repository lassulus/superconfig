{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.lass.hermes.instances.c3gsm;
  vars = config.secrets.store;
  staging = import ../../services/c3gsm-staging/common.nix;

  # The c3gsm room in lass's Clank space. Everyone in it may talk to the bot.
  room = "!AesLMLTyQE7w2Y6mE4AEwaGd-xmFs2KtV7tdux6p1pg";
in
{
  imports = [ ./.. ];

  # Hermes for the c3gsm room, reachable over Matrix as
  # @hermes-c3gsm:lassul.us. Unit hermes-c3gsm.service, user and group
  # hermes-c3gsm, state in /var/lib/hermes-c3gsm (module defaults).
  lass.hermes.instances.c3gsm = {
    extraPackages = [
      pkgs.git
      config.nix.package
    ];

    # The room is one shared conversation: everyone talks to the same
    # session instead of one per sender (Hermes' default).
    initialSettings.group_sessions_per_user = false;

    initialSettings.model = {
      provider = "custom:ai";
      default = "qwen";
    };

    # No command approval prompts (lass): everyone in the room talks to the
    # bot and can't judge approval requests. Secret redaction stays on.
    initialSettings.approvals.mode = "off";

    initialSettings.custom_providers = [
      # Qwen4 35B-A3B on the chair's GPUs through Mic92's gateway, which needs
      # no key from retiolum and falls back to p0's Qwen when they are down.
      {
        name = "ai";
        base_url = "http://ai.r:4000/v1";
        api_mode = "chat_completions";
        context_length = 131072;
      }
    ];
    # The default is qwen. `/model claude --once` answers only the next message
    # with Claude, `/model claude` switches the session, `/model reset` goes back.
    initialSettings.model_aliases.claude = {
      model = "claude-opus-5-5";
      provider = "anthropic";
    };
    initialSettings.model_aliases.qwen = {
      model = "qwen";
      provider = "custom:ai";
      base_url = "http://ai.r:4000/v1";
    };
    # Qwen4 has no "medium" (Hermes' default): the gateway would answer from p0.
    initialSettings.agent.reasoning_overrides.qwen = "high";

    # Also gates invites and DMs.
    initialSettings.matrix.allowed_users = [ "@lassulus:lassul.us" ];

    # Every sender in the room is authorized.
    initialSettings.platforms.matrix.group_allowed_chats = [ room ];

    # The bot reads every room message (no mention needed), so the shared
    # session has the whole conversation. Messages meant for someone else are
    # answered with the silence marker, which Hermes drops with allow_silence
    # (without it, it posts a notice instead).
    initialSettings.platforms.matrix.allow_silence = true;
    initialSettings.matrix.require_mention = false;
    initialSettings.matrix.channel_prompts.${room} = ''
      Every message in this room reaches you, also those not meant for you.
      If a message is addressed to another person or bot (starts with their
      name, e.g. "slopulus ..." or "lassulus: ...", mentions only them, or
      replies to another person's message) or is just people talking among
      themselves, take it in as context and answer with exactly [SILENT].
      Answer messages meant for you or the room as a whole.
    '';

    initialSettings.agent.system_prompt = ''
      Staging instances: https://<name>.${staging.domain} (login on
      id.lassul.us) reaches a Caddy on this host. To deploy an app there:
      1. Build it with nix into a GC root: `nix build <flake>#<pkg>
         --out-link ~/staging/<name>/result`.
      2. Run it as a systemd user unit, never from the terminal (those
         processes die whenever this bot restarts): write
         ~/.config/systemd/user/staging-<name>.service (ExecStart from
         ~/staging/<name>/result, listen on 127.0.0.1 with a port of
         18000-18999 not used in the Caddyfile, state under
         ~/staging/<name>, logs via StandardOutput= and StandardError=
         append:%h/staging/<name>/log, Restart=on-failure,
         WantedBy=default.target), then `systemctl --user daemon-reload`
         and `systemctl --user enable --now staging-<name>`. systemctl
         --user finds the user manager only with `export
         XDG_RUNTIME_DIR=/run/user/$(id -u)` in the same command.
      3. Route the name: add `http://<name>.${staging.domain} {
         reverse_proxy 127.0.0.1:<port> }` to
         ${cfg.stateDir}/staging/Caddyfile; saving it reloads Caddy.
      4. Test: `curl -H 'Host: <name>.${staging.domain}'
         http://127.0.0.1:${toString staging.port}`, then post the https URL.
      Removing an instance: disable the unit, delete its Caddy block and
      ~/staging/<name>.
    '';

    # Answer in the room, not in a new thread per message.
    initialSettings.matrix.auto_thread = false;

    # slopulus is in the room too and only answers lassulus; the two bots
    # must not answer each other.
    initialSettings.matrix.ignore_user_patterns = [ "^@slopulus:lassul\\.us$" ];

    environment = {
      MATRIX_HOMESERVER = "https://matrix.lassul.us";
      MATRIX_USER_ID = "@hermes-c3gsm:lassul.us";
      MATRIX_E2EE_MODE = "optional";
      MATRIX_RECOVERY_KEY_OUTPUT_FILE = "${cfg.stateDir}/.hermes/matrix-recovery-key";
    };

    # hermes-c3gsm shares hermes-brockman's model token.
    environmentFiles = [
      vars.hermes-c3gsm-matrix.files."matrix.env".path
      vars.hermes-brockman-model.files.env.path
    ];
  };

  # SQLite files are dumped with .backup instead of copied live.
  lass.backup.state.hermes-c3gsm = {
    folders = [ cfg.stateDir ];
    exclude = [
      "${cfg.stateDir}/.cache"
      "${cfg.stateDir}/.hermes/cache"
      "${cfg.stateDir}/*.db"
      "${cfg.stateDir}/*.db-wal"
      "${cfg.stateDir}/*.db-shm"
    ];
    preBackup = ''
      rm -rf /var/backup/hermes-c3gsm
      cd ${cfg.stateDir}
      ${pkgs.findutils}/bin/find . -name '*.db' -not -path './.cache/*' -not -path './.hermes/cache/*' -type f | while read -r f; do
        mkdir -p "/var/backup/hermes-c3gsm/$(dirname "$f")"
        # a *.db that is no SQLite database (e.g. a Windows Thumbs.db) is copied as is
        if [ "$(head -c 15 "$f" | tr -d '\0')" = "SQLite format 3" ]; then
          ${pkgs.sqlite}/bin/sqlite3 -cmd ".timeout 60000" "$f" ".backup '/var/backup/hermes-c3gsm/$f'"
        else
          cp "$f" "/var/backup/hermes-c3gsm/$f"
        fi
      done
    '';
    # sqlite needs the WAL/shm files next to each database
    readWritePaths = [ cfg.stateDir ];
  };

  secrets.store.hermes-c3gsm-matrix = {
    prompts.matrix-access-token.description = "Matrix access token for @hermes-c3gsm:lassul.us";
    files."matrix.env" = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "hermes-c3gsm-matrix";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            echo "MATRIX_ACCESS_TOKEN=$(cat "$prompts"/matrix-access-token)" > "$out/matrix.env"
          '';
        }
      );
  };
}
