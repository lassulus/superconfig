let
  domain = "id.lassul.us";
  port = 1411;
in
{
  self,
  stalwartTokenDir,
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.zitadel;
  vars = config.secrets.store.zitadel.files;
  # zitadel runs as user zitadel, the root-only secrets come as credentials
  creds = "/run/credentials/zitadel.service";
  yaml = pkgs.formats.yaml { };
  configFile = yaml.generate "config.yaml" cfg.settings;
  args = lib.cli.toCommandLineShellGNU { } {
    config = [ configFile ];
    steps = [
      (yaml.generate "steps.yaml" cfg.steps)
      "${creds}/steps.yaml"
    ];
    masterkeyFile = cfg.masterKeyFile;
    inherit (cfg) tlsMode;
  };
  idpCredentials = name: url: {
    files.client_id = { };
    files.client_secret = { };
    prompts.client_id.description = ''
      ${name} login on ${domain}: client id of an OAuth app (${url})
      with the callback URL
        https://${domain}/ui/login/login/externalidp/callback
      Leave empty to not offer ${name} logins.
    '';
    prompts.client_secret.description = "${name} login on ${domain}: client secret of that OAuth app";
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "idp-credentials";
          runtimeInputs = [
            pkgs.coreutils
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            cat "$prompts/client_id" > "$out/client_id"
            cat "$prompts/client_secret" > "$out/client_secret"
          '';
        }
      );
  };
in
{
  lass.ports = {
    ${toString port} = "zitadel";
    ${toString config.services.postgresql.settings.port} = "postgresql";
  };

  # Zitadel: identity provider for lassul.us services (OIDC). Anyone can
  # register; users sign in with a passkey or an external login (GitHub,
  # Google, their own OpenID provider via byoidc) linked to their account. The
  # login policy, these logins and the services' projects and OIDC apps come from
  # lass.zitadel (modules/zitadel); the zitadel-reconcile service applies
  # them. Further IdPs and the grants of "managed" projects are done in the
  # console at https://id.lassul.us/ui/console.
  #
  # Example projects for services on other hosts, once they speak OIDC (the
  # client secret ends up in /var/lib/zitadel-apps/<project>-<app>.env here):
  #   lass.zitadel.projects.assist = {
  #     access = "declarative";
  #     users = [ "lass@lassul.us" ];
  #     apps.web.redirectUris = [ "https://assist.lassul.us/<callback>" ];
  #   };

  secrets.store.zitadel = {
    files."masterkey" = { };
    # initial password of the admin user lass, changed at first login
    files."admin-password".deploy = false;
    files."steps.yaml" = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "zitadel";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.jq
            pkgs.openssl
            pkgs.pwgen
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            openssl rand -hex 16 | tr -d '\n' > "$out/masterkey"
            pwgen -s -c -n -y 32 1 | tr -d '\n' > "$out/admin-password"
            jq -n --rawfile pw "$out/admin-password" \
              '{FirstInstance: {Org: {Human: {Password: $pw}}}}' > "$out/steps.yaml"
          '';
        }
      );
  };

  services.zitadel = {
    enable = true;
    package = self.packages.${pkgs.stdenv.hostPlatform.system}.zitadel;
    masterKeyFile = "${creds}/masterkey";
    settings = {
      # daily usage report to zitadel.com, on by default
      ServicePing.Enabled = false;
      # a new instance would otherwise send logins to the separate Login V2 app, which isn't deployed
      DefaultInstance.Features.LoginV2.Required = false;
      Port = port;
      ExternalDomain = domain;
      ExternalPort = 443;
      ExternalSecure = true;
      Machine.Identification = {
        PrivateIp.Enabled = false;
        Hostname.Enabled = true;
        Webhook.Enabled = false;
      };
      Database.postgres = {
        Host = "/run/postgresql";
        Port = config.lass.servicePorts.postgresql;
        Database = "zitadel";
        User.Username = "zitadel";
        Admin.Username = "zitadel";
        Admin.ExistingDatabase = "zitadel";
      };
    };
    steps.FirstInstance = {
      InstanceName = "lassul.us";
      Org = {
        Name = "lassul.us";
        Human = {
          UserName = "lass";
          FirstName = "lass";
          LastName = "lassulus";
          Email = {
            Address = "lass@lassul.us";
            Verified = true;
          };
          PasswordChangeRequired = true;
        };
      };
    };
  };

  # zitadel-invite (tools/zitadel-invite) as root, with the token of
  # zitadel-reconcile
  users.users.root.packages = [
    (pkgs.writeShellScriptBin "zitadel-invite" ''
      export ZITADEL_URL=''${ZITADEL_URL:-https://${domain}}
      export ZITADEL_TOKEN_FILE=''${ZITADEL_TOKEN_FILE:-${cfg.steps.FirstInstance.PatPath}}
      exec ${lib.getExe self.packages.${pkgs.stdenv.hostPlatform.system}.zitadel-invite} "$@"
    '')
  ];

  lass.zitadel.loginPolicy = {
    allowRegister = true;
    allowExternalIdp = true;
    allowUsernamePassword = true;
    passwordlessType = "PASSWORDLESS_TYPE_ALLOWED";
  };
  # Verification codes and password resets. Zitadel asks every user whose
  # address is unverified (registration, byoidc) to verify it before the
  # login finishes. Sent as id@lassul.us with its app password `smtp` from
  # the mail server here (configs/stalwart), which DKIM-signs it; until that
  # exists, zitadel-reconcile leaves SMTP alone.
  lass.zitadel.smtp = {
    senderAddress = "id@lassul.us";
    senderName = "lassul.us ID";
    host = "mail.lassul.us:465";
    tls = true;
    user = "id@lassul.us";
    passwordFile = "${stalwartTokenDir}/id@lassul.us-smtp";
  };
  lass.zitadel.idps = {
    GitHub = {
      type = "github";
      clientIdFile = config.secrets.store.zitadel-github.files.client_id.path;
      clientSecretFile = config.secrets.store.zitadel-github.files.client_secret.path;
      scopes = [
        "read:user"
        "user:email"
      ];
    };
    Google = {
      type = "google";
      clientIdFile = config.secrets.store.zitadel-google.files.client_id.path;
      clientSecretFile = config.secrets.store.zitadel-google.files.client_secret.path;
      scopes = [
        "openid"
        "profile"
        "email"
      ];
    };
    # byoidc (configs/byoidc.nix): sign in with any OpenID provider. Anyone
    # can run one that claims any email address, so these accounts are never
    # linked to existing ones.
    byoidc = {
      type = "oidc";
      name = "Your own provider";
      issuer = "https://byoidc.lassul.us";
      clientId = "zitadel";
      clientSecretFile = config.secrets.store.byoidc.files."client-secret".path;
      providerOptions = {
        isLinkingAllowed = false;
        isCreationAllowed = true;
        isAutoCreation = true;
        isAutoUpdate = true;
      };
    };
    # dbalan's Zitadel (auth.0xc0fee.dev, the c3gsm docs login). Its admin
    # can claim any email address, so like byoidc: new accounts only.
    dbalan = {
      type = "oidc";
      name = "auth.0xc0fee.dev";
      issuer = "https://auth.0xc0fee.dev";
      clientId = "403670017322824865";
      clientSecretFile = config.secrets.store.zitadel-dbalan.files.client_secret.path;
      providerOptions = {
        isLinkingAllowed = false;
        isCreationAllowed = true;
        isAutoCreation = true;
        isAutoUpdate = true;
      };
    };
  };
  secrets.store.zitadel-dbalan = {
    files.client_secret = { };
    prompts.client_secret.description = "dbalan login on ${domain}: client secret of the id.lassul.us app on auth.0xc0fee.dev";
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "zitadel-dbalan";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            cat "$prompts/client_secret" > "$out/client_secret"
          '';
        }
      );
  };
  secrets.store.zitadel-github = idpCredentials "GitHub" "https://github.com/settings/applications/new";
  secrets.store.zitadel-google = idpCredentials "Google" "https://console.cloud.google.com/apis/credentials";

  # The other way round: auth.0xc0fee.dev (Zitadel, the login of
  # docs.c3gsm.de) offers id.lassul.us as a generic OIDC IdP with this
  # client. zitadel-reconcile writes its id and secret to
  # /var/lib/zitadel-apps/auth-0xc0fee-web.env; they go to that instance's
  # admin. The redirect URIs are the IdP callbacks of its v1 and v2 login.
  lass.zitadel.projects.auth-0xc0fee = {
    access = "declarative";
    users = [ "lass@lassul.us" ];
    apps.web.redirectUris = [
      "https://auth.0xc0fee.dev/ui/login/login/externalidp/callback"
      "https://auth.0xc0fee.dev/idps/callback"
    ];
  };

  # The database and its owner come from ensureDatabases/ensureUsers, so the
  # zitadel role needs no CREATEROLE/CREATEDB. `zitadel init zitadel` creates
  # only the schemas inside it; start-from-setup then skips the role and
  # database creation that start-from-init would attempt.
  systemd.services.zitadel = {
    after = [ "postgresql.target" ];
    requires = [ "postgresql.target" ];
    serviceConfig = {
      LoadCredential = [
        "masterkey:${vars."masterkey".path}"
        "steps.yaml:${vars."steps.yaml".path}"
      ];
      ExecStartPre = "${lib.getExe' cfg.package "zitadel"} init zitadel --config ${configFile}";
      ExecStart = lib.mkForce "${lib.getExe' cfg.package "zitadel"} start-from-setup ${args}";
    };
  };

  services.postgresql = {
    enable = true;
    ensureDatabases = [ "zitadel" ];
    ensureUsers = [
      {
        name = "zitadel";
        ensureDBOwnership = true;
      }
    ];
  };

  # users, passkeys, IdP links, OIDC apps; its secrets are encrypted with the
  # masterkey from secrets.store.zitadel
  lass.backup.state.zitadel.preBackup = ''
    mkdir -p /var/backup/postgresql
    ${pkgs.sudo}/bin/sudo -u postgres ${config.services.postgresql.package}/bin/pg_dump \
      zitadel | ${pkgs.gzip}/bin/gzip > /var/backup/postgresql/zitadel.sql.gz
  '';

  # Zitadel serves the console, OIDC and its gRPC APIs on one port over h2c.
  services.nginx.virtualHosts.${domain} = {
    enableACME = true;
    forceSSL = true;
    locations."/".extraConfig = ''
      grpc_pass grpc://127.0.0.1:${toString port};
      grpc_set_header Host $host;
    '';
  };
}
