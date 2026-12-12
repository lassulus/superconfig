{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.lass.hermes.instances.c3gsm;
  vars = config.secrets.store;
  staging = import ../../configs/services/c3gsm-staging/common.nix;

  # The c3gsm room in lass's Clank space. Everyone in it may talk to the bot.
  room = "!AesLMLTyQE7w2Y6mE4AEwaGd-xmFs2KtV7tdux6p1pg";
in
{
  imports = [ ../../configs/hermes-agent ];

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
    settings.group_sessions_per_user = false;

    settings.model = {
      provider = "anthropic";
      default = "claude-opus-5-5";
    };

    # Every sender in the room is authorized.
    settings.platforms.matrix.group_allowed_chats = [ room ];

    settings.agent.system_prompt = ''
      Staging instances: https://<name>.${staging.domain} (login on
      id.lassul.us) reaches a Caddy on this host. Route a name to a service
      by adding `http://<name>.${staging.domain} { reverse_proxy
      127.0.0.1:<port> }` to ${cfg.stateDir}/staging/Caddyfile; saving it
      reloads Caddy. Test locally with `curl -H 'Host:
      <name>.${staging.domain}' http://127.0.0.1:${toString staging.port}`.
    '';

    environment = {
      MATRIX_HOMESERVER = "https://matrix.lassul.us";
      MATRIX_USER_ID = "@hermes-c3gsm:lassul.us";
      # Also gates invites and DMs.
      MATRIX_ALLOWED_USERS = "@lassulus:lassul.us";
      MATRIX_E2EE_MODE = "optional";
      MATRIX_RECOVERY_KEY_OUTPUT_FILE = "${cfg.stateDir}/.hermes/matrix-recovery-key";
      # Only messages that mention the bot (pill or "hermes-c3gsm") reach it.
      MATRIX_REQUIRE_MENTION = "true";
      # Answer in the room, not in a new thread per message.
      MATRIX_AUTO_THREAD = "false";
      # slopulus is in the room too and only answers lassulus; the two bots
      # must not answer each other.
      MATRIX_IGNORE_USER_PATTERNS = "^@slopulus:lassul\\.us$";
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
        ${pkgs.sqlite}/bin/sqlite3 -cmd ".timeout 60000" "$f" ".backup '/var/backup/hermes-c3gsm/$f'"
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
