{
  self,
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.lass.hermes.instances.glotz;
  vars = config.secrets.store;
in
{
  imports = [ ./.. ];

  # Hermes that controls the glotz.lassul.us channel (tools/tv on neoprism),
  # reachable over Matrix as @hermes-glotz:lassul.us. Unit
  # hermes-glotz.service, user and group hermes-glotz, state in
  # /var/lib/hermes-glotz (module defaults).
  lass.hermes.instances.glotz = {
    settings.model = {
      provider = "anthropic";
      default = "claude-sonnet-5";
    };

    # Anyone in the glotz room may talk to the bot (with an @mention).
    settings.platforms.matrix.group_allowed_chats = [
      "!29mLBS2u2arLRT6qCizwZTq48O8-gPZnzbXXA_ir3ss" # glotz
    ];

    # No built-in toolsets: only the glotz MCP server's tools. A listed MCP
    # server name selects only that server.
    settings.platform_toolsets.matrix = [ "glotz" ];
    # The model gets the glotz tools directly, not behind the
    # tool_search/tool_describe/tool_call bridge.
    settings.tools.tool_search.enabled = "off";

    # The keys reach only this child, through its env.
    settings.mcp_servers.glotz = {
      command = lib.getExe self.packages.${pkgs.stdenv.hostPlatform.system}.glotz-mcp;
      env = lib.genAttrs [
        "TV_URL"
        "TV_ADMIN_KEY"
        "JELLYSEERR_URL"
        "JELLYSEERR_API_KEY"
        "JELLYFIN_URL"
        "JELLYFIN_API_KEY"
      ] (name: "\${${name}}");
      # no resource/prompt utility tools, the server has neither
      tools = {
        resources = false;
        prompts = false;
      };
      timeout = 180;
    };

    settings.agent.system_prompt = ''
      You are the bot of the glotz TV channel, a 24/7 stream. You act only
      through your glotz tools. Times are Europe/Berlin. For "X at <time>"
      add a slot, for "play X" play it now, for "after this" queue it next.
      A series name needs list_episodes first to find the episode ids. Never
      reveal the channel's URL.
    '';

    environment = {
      MATRIX_HOMESERVER = "https://matrix.lassul.us";
      MATRIX_USER_ID = "@hermes-glotz:lassul.us";
      # Also gates invites and DMs.
      MATRIX_ALLOWED_USERS = "@lassulus:lassul.us";
      MATRIX_E2EE_MODE = "optional";
      MATRIX_RECOVERY_KEY_OUTPUT_FILE = "${cfg.stateDir}/.hermes/matrix-recovery-key";
      # slopulus is in the room too; the two bots must not answer each other.
      MATRIX_IGNORE_USER_PATTERNS = "^@slopulus:lassul\\.us$";
    };

    # hermes-glotz shares hermes-brockman's model token.
    environmentFiles = [
      vars.hermes-glotz-matrix.files."matrix.env".path
      vars.hermes-brockman-model.files.env.path
      vars.hermes-glotz-keys.files.env.path
    ];
  };

  # SQLite files are dumped with .backup instead of copied live.
  lass.backup.state.hermes-glotz = {
    folders = [ cfg.stateDir ];
    exclude = [
      "${cfg.stateDir}/.cache"
      "${cfg.stateDir}/.hermes/cache"
      "${cfg.stateDir}/*.db"
      "${cfg.stateDir}/*.db-wal"
      "${cfg.stateDir}/*.db-shm"
    ];
    preBackup = ''
      rm -rf /var/backup/hermes-glotz
      cd ${cfg.stateDir}
      ${pkgs.findutils}/bin/find . -name '*.db' -not -path './.cache/*' -not -path './.hermes/cache/*' -type f | while read -r f; do
        mkdir -p "/var/backup/hermes-glotz/$(dirname "$f")"
        # a *.db that is no SQLite database (e.g. a Windows Thumbs.db) is copied as is
        if [ "$(head -c 15 "$f" | tr -d '\0')" = "SQLite format 3" ]; then
          ${pkgs.sqlite}/bin/sqlite3 -cmd ".timeout 60000" "$f" ".backup '/var/backup/hermes-glotz/$f'"
        else
          cp "$f" "/var/backup/hermes-glotz/$f"
        fi
      done
    '';
    # sqlite needs the WAL/shm files next to each database
    readWritePaths = [ cfg.stateDir ];
  };

  secrets.store.hermes-glotz-matrix = {
    prompts.matrix-access-token.description = "Matrix access token for @hermes-glotz:lassul.us";
    files."matrix.env" = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "hermes-glotz-matrix";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            echo "MATRIX_ACCESS_TOKEN=$(cat "$prompts"/matrix-access-token)" > "$out/matrix.env"
          '';
        }
      );
  };

  secrets.store.hermes-glotz-keys = {
    prompts.env.description = "Env lines for the glotz MCP server: TV_URL=https://glotz.lassul.us/<secret>/, TV_ADMIN_KEY, JELLYSEERR_URL, JELLYSEERR_API_KEY, JELLYFIN_URL, JELLYFIN_API_KEY";
    files.env = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "hermes-glotz-keys";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            cat "$prompts/env" > "$out/env"
          '';
        }
      );
  };
}
