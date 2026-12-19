# gitea-mq (github.com/Mic92/gitea-mq): merge queue for git.lassul.us. A
# PR whose auto-merge ("Merge when checks succeed") is scheduled is merged
# into the current target branch on gitea-mq/<pr>; nixbot builds that
# branch, and only when its checks pass gitea-mq sets its own status
# `gitea-mq` on the PR to success, which lets Gitea's auto-merge go through.
#
# Managed are the repositories with the topic merge-queue that the Gitea
# user gitea-mq is an admin collaborator of (gitea-mq's topic discovery
# skips the others). gitea-mq makes their webhook and adds `gitea-mq` to
# existing branch protections, but creates none; gitea-mq-gitea gives the
# default branch of each one that requires nixbot's checks and its own,
# also from admins.
#
# Gitea on this machine reaches gitea-mq on loopback, no vhost: the
# dashboard is only on 127.0.0.1 (the status links point there too).
{
  config,
  lib,
  pkgs,
  self,
  ...
}:
let
  gitea = config.services.gitea;
  port = config.lass.servicePorts.gitea-mq;
  url = "http://127.0.0.1:${toString port}";
  topic = "merge-queue";
  # nixbot's statuses and topic (configs/services/nixbot); a repository
  # nixbot does not build only requires gitea-mq's own
  nixbotTopic = "build-with-buildbot";
  nixbotChecks = [
    "nixbot/nix-eval"
    "nixbot/nix-build"
  ];
  secrets = "/var/lib/gitea-mq-gitea";
in
{
  imports = [ self.inputs.gitea-mq.nixosModules.default ];

  lass.ports."3011" = "gitea-mq";

  services.gitea-mq = {
    enable = true;
    giteaUrl = "https://git.lassul.us";
    giteaTokenFile = "${secrets}/token";
    webhookSecretFile = config.secrets.store.gitea-mq.files.webhook-secret.path;
    inherit topic;
    listenAddr = "127.0.0.1:${toString port}";
    externalUrl = url;
    # Gitea sends no webhook when auto-merge is scheduled: this is how long a
    # PR whose checks are already green waits to be queued (default 15m)
    idlePollInterval = "1m";
    # nixbot fetches refs/heads/*, hidden gitea-mq/* branches would not be
    # built
    hideRefFromClients = false;
  };

  # webhooks to loopback need an allow entry
  services.gitea.settings.security = {
    EGRESS_MODE = "lax";
    ALLOWED_HOST_LIST = "127.0.0.1:${toString port}";
  };

  services.postgresql = {
    ensureDatabases = [ "gitea-mq" ];
    ensureUsers = [
      {
        name = "gitea-mq";
        ensureDBOwnership = true;
      }
    ];
  };

  secrets.store.gitea-mq = {
    files.webhook-secret = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "gitea-mq";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.openssl
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            openssl rand -hex 32 | tr -d '\n' > "$out"/webhook-secret
          '';
        }
      );
  };

  systemd.services.gitea-mq = {
    wants = [ "gitea-mq-gitea.service" ];
    after = [ "gitea-mq-gitea.service" ];
  };

  # The Gitea user gitea-mq and its API token (the scopes of gitea-mq's
  # README), made once and again when lost, the way nixbot-gitea does it.
  # Every 5 minutes, for repositories tagged later: the branch protection
  # of each managed repository's default branch, made with pushes allowed
  # (force pushes not), and its required checks and the block of the admin
  # override kept as they are here.
  systemd.services.gitea-mq-gitea = {
    wants = [ "gitea.service" ];
    after = [ "gitea.service" ];
    startAt = "*:0/5";
    path = [
      gitea.package
      config.services.postgresql.package
      pkgs.curl
      pkgs.jq
      pkgs.openssl
      pkgs.util-linux
    ];
    environment = {
      GITEA_WORK_DIR = gitea.stateDir;
      GITEA_CUSTOM = gitea.customDir;
      HOME = gitea.stateDir;
    };
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "gitea-mq-gitea";
      StateDirectoryMode = "0700";
      UMask = "0077";
      WorkingDirectory = secrets;
    };
    script = ''
      api=http://127.0.0.1:${toString gitea.settings.server.HTTP_PORT}/api/v1
      as_gitea() { runuser -u ${gitea.user} -- "$@"; }

      for _ in $(seq 120); do
        curl -fsS -o /dev/null "$api/version" && break
        sleep 1
      done

      if [ "$(as_gitea psql -tA ${gitea.database.name} -c "select count(*) from \"user\" where lower_name = 'gitea-mq'")" = 0 ]; then
        as_gitea gitea admin user create --username gitea-mq --email gitea-mq@git.lassul.us \
          --random-password --must-change-password=false > /dev/null
      fi

      gitea_api() {
        curl -fsS -H @<(printf 'Authorization: token %s\n' "$(cat token)") \
          -H 'Content-Type: application/json' "$@"
      }

      if [ ! -s token ] || ! gitea_api -o /dev/null "$api/repos/search?limit=1"; then
        password=$(openssl rand -hex 32)
        as_gitea gitea admin user change-password --username gitea-mq \
          --password "$password" --must-change-password=false
        login_api() {
          curl -fsS -K <(printf 'user = "gitea-mq:%s"\n' "$password") \
            -H 'Content-Type: application/json' "$@"
        }
        login_api -X DELETE "$api/users/gitea-mq/tokens/gitea-mq" || true
        login_api -d '{"name": "gitea-mq", "scopes": ["write:repository", "write:issue"]}' \
          "$api/users/gitea-mq/tokens" | jq -re .sha1 > token.new
        mv token.new token
        as_gitea gitea admin user change-password --username gitea-mq \
          --password "$(openssl rand -hex 32)" --must-change-password=false
        # it reads the token on start
        systemctl try-restart --no-block gitea-mq.service
      fi

      for page in $(seq 100); do
        found=$(gitea_api "$api/repos/search?q=${topic}&topic=true&limit=50&page=$page")
        jq -c --arg topic ${topic} --arg nixbot ${nixbotTopic} --argjson checks '${builtins.toJSON nixbotChecks}' '
          .data[] | select(.permissions.admin and any(.topics[]; . == $topic)) | {
            repo: .full_name,
            branch: .default_branch,
            want: {
              enable_status_check: true,
              status_check_contexts: ((if any(.topics[]; . == $nixbot) then $checks else [] end) + ["gitea-mq"]),
              block_admin_merge_override: true
            }
          }' <<< "$found" | while read -r managed; do
          repo=$(jq -r .repo <<< "$managed")
          branch=$(jq -r .branch <<< "$managed")
          want=$(jq -c .want <<< "$managed")
          rule=$(gitea_api "$api/repos/$repo/branch_protections" | jq -c --arg branch "$branch" '.[] | select(.rule_name == $branch)')
          if [ -z "$rule" ]; then
            gitea_api -o /dev/null -d "$(jq -c --arg branch "$branch" '. + {rule_name: $branch, enable_push: true}' <<< "$want")" \
              "$api/repos/$repo/branch_protections"
            echo "$repo: protected $branch"
          elif ! jq -e --argjson want "$want" '. as $rule | $want | to_entries | all($rule[.key] == .value)' <<< "$rule" > /dev/null; then
            gitea_api -o /dev/null -X PATCH -d "$want" "$api/repos/$repo/branch_protections/$branch"
            echo "$repo: updated the protection of $branch"
          fi
        done
        [ "$(jq '.data | length' <<< "$found")" -lt 50 ] && break
      done
    '';
  };

  # the queue
  lass.backup.state.gitea-mq.preBackup = ''
    mkdir -p /var/backup/postgresql
    ${pkgs.sudo}/bin/sudo -u postgres ${config.services.postgresql.package}/bin/pg_dump \
      gitea-mq | ${pkgs.gzip}/bin/gzip > /var/backup/postgresql/gitea-mq.sql.gz
  '';
}
