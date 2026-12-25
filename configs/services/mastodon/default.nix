# Mastodon at mastodier.ulus.io, login only via id.lassul.us.
{
  config,
  pkgs,
  ...
}:
let
  # Part of every handle (@lass@mastodier.ulus.io) and of every account
  # and post URL other servers have stored: it can't be changed once the
  # server has federated. A new domain means a new server (new database),
  # and every user moving their account there.
  domain = "mastodier.ulus.io";
  cfg = config.services.mastodon;
  zitadelUnit = {
    wants = [ "zitadel-reconcile.service" ];
    after = [ "zitadel-reconcile.service" ];
  };
in
{
  # Accounts are found by preferred_username (OIDC_UID_FIELD), as Mastodon
  # also makes the handle from it (`sub` would give @<number>). Someone who
  # takes over a freed login name gets that account, so only listed users.
  lass.zitadel.projects.mastodon = {
    access = "declarative";
    users = [ "lass@lassul.us" ];
    apps.web = {
      redirectUris = [ "https://${domain}/auth/auth/openid_connect/callback" ];
      envFile = {
        clientIdVariable = "OIDC_CLIENT_ID";
        clientSecretVariable = "OIDC_CLIENT_SECRET";
      };
    };
  };

  services.mastodon = {
    enable = true;
    localDomain = domain;
    # a handful of users; 0 is Puma without a cluster master
    webProcesses = 0;
    sidekiqThreads = 10;
    streamingProcesses = 1;
    # copies of other servers' media
    mediaAutoRemove.olderThanDays = 7;
    # Stalwart (configs/stalwart) relays for localhost
    smtp = {
      createLocally = false;
      port = config.lass.servicePorts.stalwart-smtp;
      fromAddress = "Mastodierulus <mastodon@lassul.us>";
    };
    extraConfig = {
      # visitors land on the first account's profile (@me) instead of the
      # empty Explore page
      SINGLE_USER_MODE = "true";

      SMTP_DOMAIN = "lassul.us";
      SMTP_AUTH_METHOD = "none";
      SMTP_ENABLE_STARTTLS_AUTO = "false";

      OMNIAUTH_ONLY = "true";
      ONE_CLICK_SSO_LOGIN = "true";
      OIDC_ENABLED = "true";
      OIDC_DISPLAY_NAME = "lassul.us ID";
      OIDC_ISSUER = "https://id.lassul.us";
      OIDC_DISCOVERY = "true";
      OIDC_SCOPE = "openid,profile,email";
      OIDC_UID_FIELD = "preferred_username";
      OIDC_REDIRECT_URI = "https://${domain}/auth/auth/openid_connect/callback";
    };
    extraEnvFiles = [ config.lass.zitadel.projects.mastodon.apps.web.envFile.path ];
  };

  systemd.services = {
    mastodon-init-db = zitadelUnit;
    mastodon-web = zitadelUnit;
    mastodon-sidekiq-all = zitadelUnit;
    mastodon-streaming-1 = zitadelUnit;
  };

  # Not configureNginx: it turns on recommendedProxySettings for every vhost
  # of the host. The sockets and uploads are readable by the group.
  users.groups.${cfg.group}.members = [ config.services.nginx.user ];
  services.nginx.virtualHosts.${domain} = {
    enableACME = true;
    forceSSL = true;
    root = "${cfg.package}/public";
    extraConfig = "client_max_body_size 99m;";
    locations = {
      "/".tryFiles = "$uri @mastodon";
      "@mastodon" = {
        proxyPass = "http://unix:/run/mastodon-web/web.socket";
        recommendedProxySettings = true;
      };
      "/api/v1/streaming" = {
        proxyPass = "http://unix:/run/mastodon-streaming/streaming-1.socket";
        recommendedProxySettings = true;
        proxyWebsockets = true;
        extraConfig = "proxy_buffering off;";
      };
      # hashed file names
      "/packs/".extraConfig = ''
        add_header Cache-Control "public, max-age=2419200, must-revalidate";
      '';
      # uploads: never run as a page of this origin
      "^~ /system/" = {
        alias = "/var/lib/mastodon/public-system/";
        extraConfig = ''
          add_header Cache-Control "public, max-age=2419200, immutable";
          add_header X-Content-Type-Options nosniff;
          add_header Content-Security-Policy "default-src 'none'; form-action 'none'";
        '';
      };
    };
  };

  # uploads and the generated secrets (some database columns are encrypted
  # with them), without the copies of other servers' media
  lass.backup.state.mastodon = {
    folders = [ "/var/lib/mastodon" ];
    exclude = [ "/var/lib/mastodon/public-system/cache" ];
    preBackup = ''
      mkdir -p /var/backup/postgresql
      ${pkgs.sudo}/bin/sudo -u postgres ${config.services.postgresql.package}/bin/pg_dump \
        ${cfg.database.name} | ${pkgs.gzip}/bin/gzip > /var/backup/postgresql/mastodon.sql.gz
    '';
  };
}
