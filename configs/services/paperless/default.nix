{
  config,
  lib,
  pkgs,
  stalwartTokenDir,
  ...
}:
let
  domain = "paperless.lassul.us";
  cfg = config.services.paperless;
  zitadelEnv = config.lass.zitadel.projects.paperless.apps.web.envFile.path;
  oidcEnv = "/run/paperless-oidc/oidc.env";
  paperlessServices = [
    "paperless-secret-key.service"
    "paperless-scheduler.service"
    "paperless-task-queue.service"
    "paperless-consumer.service"
    "paperless-web.service"
  ];
in
{
  lass.ports.${toString cfg.port} = "paperless";

  secrets.store.paperless-admin = {
    files."password" = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "paperless-admin";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.pwgen
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            pwgen -s 32 1 | tr -d '\n' > "$out/password"
          '';
        }
      );
  };

  services.paperless = {
    enable = true;
    inherit domain;
    passwordFile = config.secrets.store.paperless-admin.files."password".path;
    environmentFile = oidcEnv;
    settings = {
      PAPERLESS_OCR_LANGUAGE = "deu+eng";
      PAPERLESS_TIME_ZONE = "Europe/Berlin";
      PAPERLESS_APPS = "allauth.socialaccount.providers.openid_connect";
      PAPERLESS_SOCIAL_AUTO_SIGNUP = true;
      # only the login form; API tokens and basic auth keep working
      PAPERLESS_DISABLE_REGULAR_LOGIN = true;
    };
  };

  # documents, index and classifier; the SQLite database is dumped
  # consistently instead of copied
  lass.backup.state.paperless = {
    folders = [ "/var/lib/paperless" ];
    exclude = [ "/var/lib/paperless/db.sqlite3*" ];
    preBackup = ''
      ${pkgs.sqlite}/bin/sqlite3 -cmd ".timeout 60000" /var/lib/paperless/db.sqlite3 ".backup /var/backup/paperless.sqlite3"
    '';
    # WAL-mode SQLite readers need to write the -shm file
    readWritePaths = [ "/var/lib/paperless" ];
  };

  # Zitadel (id.lassul.us) login, only for users with a grant on the project.
  # zitadel-reconcile writes the client id/secret to zitadelEnv.
  lass.zitadel.projects.paperless = {
    access = "declarative";
    users = [ "lass@lassul.us" ];
    apps.web = {
      redirectUris = [ "https://${domain}/accounts/oidc/zitadel/login/callback/" ];
      authMethod = "post";
    };
  };

  # Builds PAPERLESS_SOCIALACCOUNT_PROVIDERS with the client secret into
  # oidcEnv, the paperless environmentFile. Accounts are keyed by `sub`.
  systemd.services.paperless-oidc-env = {
    wants = [ "zitadel-reconcile.service" ];
    after = [ "zitadel-reconcile.service" ];
    before = paperlessServices;
    requiredBy = paperlessServices;
    path = [ pkgs.jq ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      RuntimeDirectory = "paperless-oidc";
      RuntimeDirectoryMode = "0700";
      RuntimeDirectoryPreserve = true;
      UMask = "0077";
      EnvironmentFile = zitadelEnv;
    };
    script = ''
      providers=$(jq -nc '{openid_connect: {APPS: [{
        provider_id: "zitadel",
        name: "lassul.us ID",
        client_id: env.CLIENT_ID,
        secret: env.CLIENT_SECRET,
        settings: {
          server_url: "https://id.lassul.us",
          token_auth_method: "client_secret_post",
          uid_field: "sub"
        }
      }]}}')
      printf "PAPERLESS_SOCIALACCOUNT_PROVIDERS='%s'\n" "$providers" > ${oidcEnv}.tmp
      mv ${oidcEnv}.tmp ${oidcEnv}
    '';
  };

  # The mail account scan@lassul.us (configs/stalwart) with its app password
  # `imap`: created if missing, server, port and password set if they
  # differ; its rules are left alone. At boot and after stalwart-reconcile
  # made a new password (it restarts this). Runs Django like the paperless
  # services, with their user and environment files (systemd reads those;
  # paperless-manage would source /run/paperless-oidc itself, which only
  # root may). The password is never printed.
  systemd.services.paperless-scan-mail-account =
    let
      scheduler = config.systemd.services.paperless-scheduler;
      update = pkgs.writeText "paperless-scan-mail-account.py" ''
        import os
        from paperless_mail.models import MailAccount

        with open(os.path.join(os.environ["CREDENTIALS_DIRECTORY"], "password")) as f:
            password = f.read().strip()
        wanted = {
            "imap_server": "mail.lassul.us",
            "imap_port": 993,
            "imap_security": MailAccount.ImapSecurity.SSL,
            "account_type": MailAccount.MailAccountType.IMAP,
            "password": password,
        }
        account = MailAccount.objects.filter(username="scan@lassul.us").first()
        if account is None:
            MailAccount.objects.create(name="scan@lassul.us", username="scan@lassul.us", **wanted)
            print("scan@lassul.us: created")
        else:
            changed = [k for k, v in wanted.items() if getattr(account, k) != v]
            for k in changed:
                setattr(account, k, wanted[k])
            if changed:
                account.save(update_fields=changed)
            print(f"scan@lassul.us: {', '.join(changed) or 'nothing'} changed")
      '';
      token = "${stalwartTokenDir}/scan@lassul.us-imap";
    in
    {
      wantedBy = [ "multi-user.target" ];
      after = [ "paperless-scheduler.service" ];
      wants = [ "paperless-scheduler.service" ];
      # the first deploy: stalwart-reconcile starts it once there is one
      unitConfig.ConditionPathExists = token;
      inherit (scheduler) environment;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = config.services.paperless.user;
        Group = config.services.paperless.group;
        inherit (scheduler.serviceConfig) EnvironmentFile;
        LoadCredential = "password:${token}";
        WorkingDirectory = config.services.paperless.dataDir;
        ExecStart = "${lib.getExe config.services.paperless.package} shell -c \"exec(open('${update}').read())\"";
      };
    };

  services.nginx.virtualHosts.${domain} = {
    enableACME = true;
    forceSSL = true;
    locations."/" = {
      proxyPass = "http://${cfg.address}:${toString cfg.port}";
      recommendedProxySettings = true;
      proxyWebsockets = true;
      extraConfig = ''
        client_max_body_size 100M;
      '';
    };
  };
}
