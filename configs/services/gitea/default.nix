# Gitea at git.lassul.us: PostgreSQL, built-in SSH server on its own port
# (public port 22 belongs to the tangled knot, configs/services/git/knot.nix),
# login only via id.lassul.us.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  domain = "git.lassul.us";
  issuer = "https://id.lassul.us";
  # the login source; also part of the callback URL
  sourceName = "id.lassul.us";
  cfg = config.services.gitea;
  httpPort = config.lass.servicePorts.gitea;
  sshPort = config.lass.servicePorts.gitea-ssh;
  envFile = config.lass.zitadel.projects.gitea.apps.web.envFile.path;
in
{
  imports = [ ./anubis.nix ];

  lass.ports = {
    "3010" = "gitea";
    "2223" = "gitea-ssh";
  };

  # Only the listed users may log in. Confidential client: Gitea's OIDC
  # login (goth's openidConnect) sends no PKCE, which Zitadel requires of
  # public clients; golang.org/x/oauth2 sends the secret as basic auth.
  lass.zitadel.projects.gitea = {
    access = "declarative";
    users = [ "lass@lassul.us" ];
    apps.web = {
      redirectUris = [ "https://${domain}/user/oauth2/${sourceName}/callback" ];
      envFile.owner = cfg.user;
    };
  };

  services.gitea = {
    enable = true;
    # Gitea 28 paints the merge button red while any required check is not
    # green, and gitea-mq's own check (configs/services/gitea-mq) only turns
    # green when the queue merges: red on every PR. The patch keeps it red
    # only for a failed check or a review/branch blocker. Gitea 29's merge
    # box (go-gitea/gitea PR 38404) is never red for pending checks; drop
    # the patch then.
    package =
      assert lib.assertMsg (lib.versionOlder pkgs.gitea.version "29")
        "gitea ${pkgs.gitea.version}: drop merge-button-red-only-on-failure.patch";
      pkgs.gitea.overrideAttrs (old: {
        patches = old.patches or [ ] ++ [ ./merge-button-red-only-on-failure.patch ];
        frontend = old.frontend.overrideAttrs (oldFrontend: {
          patches = oldFrontend.patches or [ ] ++ [ ./merge-button-red-only-on-failure.patch ];
        });
      });
    database.type = "postgres";
    lfs.enable = true;
    settings = {
      server = {
        ROOT_URL = "https://${domain}/";
        HTTP_ADDR = "127.0.0.1";
        HTTP_PORT = httpPort;
        START_SSH_SERVER = true;
        SSH_DOMAIN = domain;
        SSH_PORT = sshPort;
        BUILTIN_SSH_SERVER_USER = "git";
        # keys only for the built-in server, none for the system sshd
        SSH_CREATE_AUTHORIZED_KEYS_FILE = false;
      };
      service = {
        # also the register button of the account linking page; external
        # logins still create their account (oauth2_client)
        DISABLE_REGISTRATION = true;
        ENABLE_PASSWORD_SIGNIN_FORM = false;
        ENABLE_PASSKEY_AUTHENTICATION = false;
      };
      # A login is found by the token's sub (the source's external login
      # link); a new one gets an account named after preferred_username,
      # an existing name or email address is an error, never a link.
      oauth2_client = {
        ENABLE_AUTO_REGISTRATION = true;
        USERNAME = "preferred_username";
        ACCOUNT_LINKING = "disabled";
        OPENID_CONNECT_SCOPES = "email profile";
      };
      session.COOKIE_SECURE = true;
      # CI is buildbot
      actions.ENABLED = false;
      packages.ENABLED = false;
    };
  };

  # The login source from the client zitadel-reconcile writes to envFile:
  # added on the first start, updated on every later one, before the web
  # server reads the sources (the CLI only writes the database). A failure
  # (id.lassul.us unreachable) only leaves the source as it was.
  systemd.services.gitea = {
    wants = [ "zitadel-reconcile.service" ];
    after = [
      "zitadel-reconcile.service"
      "nginx.service"
    ];
    path = [ pkgs.gawk ];
    preStart = lib.mkAfter ''
      if [ -r ${envFile} ]; then
        args=(
          --name ${sourceName}
          --provider openidConnect
          --key "$(sed -n 's/^CLIENT_ID=//p' ${envFile})"
          --secret "$(sed -n 's/^CLIENT_SECRET=//p' ${envFile})"
          --auto-discover-url ${issuer}/.well-known/openid-configuration
        )
        id=$(gitea admin auth list | awk '$2 == "${sourceName}" { print $1 }')
        if [ -z "$id" ]; then
          gitea admin auth add-oauth "''${args[@]}"
        else
          gitea admin auth update-oauth --id "$id" "''${args[@]}"
        fi || echo "gitea: login source ${sourceName} not set" >&2
      fi
    '';
  };

  networking.firewall.allowedTCPPorts = [ sshPort ];

  # Crawlers walked every commit's src/blame/raw pages (~290k requests a
  # day). robots.txt keeps the polite ones off the expensive pages; web
  # pages go through Anubis (./anubis.nix; default rules: known AI crawlers
  # are turned away, browsers solve a proof-of-work once, search engines and
  # non-browser clients pass). git over HTTPS and the API bypass it.

  services.nginx.virtualHosts.${domain} = {
    enableACME = true;
    forceSSL = true;
    locations = {
      "/" = {
        proxyPass = "http://unix:${config.services.anubis.instances.gitea.settings.BIND}";
        recommendedProxySettings = true;
        extraConfig = "client_max_body_size 1G;";
      };
      "~ ^/[^/]+/[^/]+/(info/refs|git-upload-pack|git-receive-pack|info/lfs/)" = {
        proxyPass = "http://127.0.0.1:${toString httpPort}";
        recommendedProxySettings = true;
        # pushes over HTTPS
        extraConfig = "client_max_body_size 1G;";
      };
      "/api/" = {
        proxyPass = "http://127.0.0.1:${toString httpPort}";
        recommendedProxySettings = true;
        # release assets (APKs)
        extraConfig = "client_max_body_size 1G;";
      };
      "= /robots.txt".alias = ./robots.txt;
    };
  };

  # repositories, LFS objects, attachments, the SSH host keys and the
  # generated secrets are all below stateDir
  lass.backup.state.gitea = {
    folders = [ cfg.stateDir ];
    preBackup = ''
      mkdir -p /var/backup/postgresql
      ${pkgs.sudo}/bin/sudo -u postgres ${config.services.postgresql.package}/bin/pg_dump \
        ${cfg.database.name} | ${pkgs.gzip}/bin/gzip > /var/backup/postgresql/gitea.sql.gz
    '';
  };
}
