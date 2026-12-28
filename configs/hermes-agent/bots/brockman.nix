{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.lass.hermes.instances.brockman;
  vars = config.secrets.store;
in
{
  imports = [ ./.. ];

  # Hermes for brockman development with kmein, reachable over Matrix as
  # @hermes-brockman:lassul.us. Unit hermes-brockman.service, user and group
  # hermes-brockman, state in /var/lib/hermes-brockman (module defaults).
  lass.hermes.instances.brockman = {
    extraPackages = [
      pkgs.git
      pkgs.openssh
      pkgs.gh
      config.nix.package
    ];

    initialSettings.model = {
      provider = "anthropic";
      default = "claude-opus-5-5";
    };

    # Anyone in these rooms may talk to the bot (with an @mention); add
    # the room IDs of rooms lassulus set up with kmein. Rooms with at most
    # two members count as DMs and never match.
    initialSettings.platforms.matrix.group_allowed_chats = [ ];

    # Also gates invites and DMs, so kmein stays off this list.
    initialSettings.matrix.allowed_users = [ "@lassulus:lassul.us" ];
  };

  # The Matrix account (homeserver, user ID, access token) is in the bot's own
  # $HERMES_HOME/.env, not in Nix. Only the model token comes from here.
  systemd.services.hermes-brockman.serviceConfig.EnvironmentFile =
    vars.hermes-brockman-model.files.env.path;

  # The agent's own credentials (ssh key, gh login of the GitHub account
  # hermes-brockman, git identity) live in its home, so it can rotate them
  # itself; the backup below keeps them.
  programs.ssh.knownHosts."github.com".publicKey =
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl";

  # SQLite files are dumped with .backup instead of copied live.
  lass.backup.state.hermes-brockman = {
    folders = [ cfg.stateDir ];
    exclude = [
      "${cfg.stateDir}/.cache"
      "${cfg.stateDir}/.hermes/cache"
      "${cfg.stateDir}/*.db"
      "${cfg.stateDir}/*.db-wal"
      "${cfg.stateDir}/*.db-shm"
    ];
    preBackup = ''
      rm -rf /var/backup/hermes-brockman
      cd ${cfg.stateDir}
      ${pkgs.findutils}/bin/find . -name '*.db' -not -path './.cache/*' -not -path './.hermes/cache/*' -type f | while read -r f; do
        mkdir -p "/var/backup/hermes-brockman/$(dirname "$f")"
        # a *.db that is no SQLite database (e.g. a Windows Thumbs.db) is copied as is
        if [ "$(head -c 15 "$f" | tr -d '\0')" = "SQLite format 3" ]; then
          ${pkgs.sqlite}/bin/sqlite3 -cmd ".timeout 60000" "$f" ".backup '/var/backup/hermes-brockman/$f'"
        else
          cp "$f" "/var/backup/hermes-brockman/$f"
        fi
      done
    '';
    # sqlite needs the WAL/shm files next to each database
    readWritePaths = [ cfg.stateDir ];
  };

  secrets.store.hermes-brockman-model = {
    prompts.env.description = "Model provider env lines for hermes-brockman (e.g. ANTHROPIC_API_KEY=...)";
    files.env = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "hermes-brockman-model";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            cat "$prompts/env" > "$out/env"
          '';
        }
      );
  };
}
