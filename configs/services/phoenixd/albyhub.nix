# https://wallet.lassul.us: Alby Hub, the remote control for the Lightning
# wallet in phoenixd (./default.nix). It hands out Nostr Wallet Connect
# connections, e.g. for the Alby Go app on the phone. Those go through Alby's
# Nostr relays, end-to-end encrypted, so the phone needs no access to this
# site; it is only for setting up and revoking connections.
#
# Two logins: id.lassul.us, and Alby Hub's own password, chosen on the first
# visit. Turn on auto-unlock there (Settings), or the phone has no wallet
# after a restart until someone logs in.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  domain = "wallet.lassul.us";
  ports = config.lass.servicePorts;
  oauth2Proxy = "http://127.0.0.1:${toString ports.albyhub-oauth2-proxy}";
  # a verified address on id.lassul.us
  owner = "lass@lassul.us";
  dataDir = "/var/lib/albyhub";
  phoenixdDir = config.systemd.services.phoenixd.environment.PHOENIX_DATADIR;
in
{
  lass.ports."8788" = "albyhub";
  lass.ports."4187" = "albyhub-oauth2-proxy";

  users.users.albyhub = {
    isSystemUser = true;
    group = "albyhub";
  };
  users.groups.albyhub = { };
  systemd.tmpfiles.rules = [ "d ${dataDir} 0700 albyhub albyhub -" ];

  systemd.services.albyhub = {
    description = "Alby Hub (${domain})";
    # started with phoenixd, which waits for its seed
    wantedBy = [ "phoenixd.service" ];
    after = [ "phoenixd.service" ];
    partOf = [ "phoenixd.service" ];
    unitConfig.ConditionPathExists = "${phoenixdDir}/seed.dat";
    environment = {
      WORK_DIR = dataDir;
      DATABASE_URI = "${dataDir}/nwc.db";
      # listens on all addresses, there is no option for that; the firewall only
      # lets the containers on this host in, and those need the hub password
      PORT = toString ports.albyhub;
      BASE_URL = "https://${domain}";
      LN_BACKEND_TYPE = "PHOENIX";
      PHOENIXD_ADDRESS = "http://127.0.0.1:${toString ports.phoenixd}";
      LOG_TO_FILE = "false";
      # no Alby account
      AUTO_LINK_ALBY_ACCOUNT = "false";
      SEND_EVENTS_TO_ALBY = "false";
    };
    script = ''
      # written by phoenixd on its first start
      PHOENIXD_AUTHORIZATION=$(${pkgs.gnused}/bin/sed -n 's/^http-password=//p' "$CREDENTIALS_DIRECTORY/phoenix.conf")
      export PHOENIXD_AUTHORIZATION
      exec ${lib.getExe pkgs.albyhub}
    '';
    serviceConfig = {
      LoadCredential = "phoenix.conf:${phoenixdDir}/phoenix.conf";
      User = "albyhub";
      Group = "albyhub";
      UMask = "0077";
      Restart = "always";
      RestartSec = 10;
      MemoryMax = "1G";
      NoNewPrivileges = true;
      PrivateDevices = true;
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      ReadWritePaths = [ dataDir ];
    };
  };

  # the connections; the money is in phoenixd's seed
  lass.backup.state.albyhub = {
    folders = [ dataDir ];
    exclude = [ "${dataDir}/nwc.db*" ];
    preBackup = ''
      if [ -e ${dataDir}/nwc.db ]; then
        ${pkgs.sqlite}/bin/sqlite3 -cmd ".timeout 60000" ${dataDir}/nwc.db ".backup /var/backup/albyhub.sqlite3"
      fi
    '';
    # WAL-mode SQLite readers need to write the -shm file
    readWritePaths = [ dataDir ];
  };

  # services.oauth2-proxy is single-instance and taken by assist.lassul.us
  lass.zitadel.projects.albyhub = {
    access = "declarative";
    users = [ owner ];
    apps.web = {
      redirectUris = [ "https://${domain}/oauth2/callback" ];
      envFile = {
        clientIdVariable = "OAUTH2_PROXY_CLIENT_ID";
        clientSecretVariable = "OAUTH2_PROXY_CLIENT_SECRET";
      };
    };
  };
  systemd.services.albyhub-oauth2-proxy = {
    description = "${domain} login (id.lassul.us)";
    wantedBy = [ "multi-user.target" ];
    wants = [
      "network-online.target"
      "zitadel-reconcile.service"
    ];
    after = [
      "network-online.target"
      "zitadel-reconcile.service"
    ];
    serviceConfig = {
      ExecStart = lib.escapeShellArgs [
        (lib.getExe pkgs.oauth2-proxy)
        "--provider=oidc"
        "--oidc-issuer-url=https://id.lassul.us"
        "--redirect-url=https://${domain}/oauth2/callback"
        "--http-address=${oauth2Proxy}"
        "--authenticated-emails-file=${pkgs.writeText "albyhub-users" owner}"
        "--cookie-name=_albyhub_oauth2"
        "--cookie-secret-file=%d/cookie-secret"
        "--cookie-secure=true"
        "--skip-provider-button=true"
      ];
      EnvironmentFile = config.lass.zitadel.projects.albyhub.apps.web.envFile.path;
      LoadCredential = "cookie-secret:${
        config.secrets.store.albyhub-oauth2-proxy.files."cookie-secret".path
      }";
      DynamicUser = true;
      Restart = "on-failure";
      # id.lassul.us answers 502 while zitadel restarts (same switch)
      RestartSec = "5s";
    };
  };
  secrets.store.albyhub-oauth2-proxy = {
    files."cookie-secret" = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "albyhub-oauth2-proxy";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.openssl
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            openssl rand -hex 16 | tr -d '\n' > "$out/cookie-secret"
          '';
        }
      );
  };

  services.nginx.virtualHosts.${domain} = {
    enableACME = true;
    forceSSL = true;
    locations = {
      "/" = {
        recommendedProxySettings = true;
        proxyPass = "http://127.0.0.1:${toString ports.albyhub}";
        extraConfig = ''
          auth_request /oauth2/auth;
          error_page 401 = @login;
        '';
      };
      "/oauth2/" = {
        recommendedProxySettings = true;
        proxyPass = oauth2Proxy;
      };
      "= /oauth2/auth" = {
        recommendedProxySettings = true;
        proxyPass = oauth2Proxy;
        extraConfig = ''
          proxy_pass_request_body off;
          proxy_set_header Content-Length "";
        '';
      };
      "@login".return = "307 /oauth2/start?rd=$request_uri";
    };
  };
}
