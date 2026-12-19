# The public side of the c3gsm staging instances (common.nix): the wildcard
# cert and the login. Every name needs a login on id.lassul.us with a grant
# on the Zitadel project c3gsm (given in the console); one cookie for
# .c3gsm.lassul.us covers all instances, so the login happens once on
# c3gsm.lassul.us.
let
  common = import ./common.nix;
  oauth2ProxyPort = 4186;
in
{
  config,
  lib,
  pkgs,
  self,
  ...
}:
let
  oauth2Proxy = "http://127.0.0.1:${toString oauth2ProxyPort}";
  backend = self.inputs.kartei.hosts.${common.backend}.nets.retiolum.ip4.addr;
in
{
  lass.ports.${toString oauth2ProxyPort} = "c3gsm-staging-oauth2-proxy";

  # Wildcard only: per-name certs would publish every instance name in the
  # Certificate Transparency logs. DNS-01 against our own knot, see
  # _acme-challenge.c3gsm.lassul.us in configs/dns/knot.nix.
  security.acme.certs.${common.domain} = {
    extraDomainNames = [ "*.${common.domain}" ];
    dnsProvider = "rfc2136";
    # recursive resolvers may have cached the *.lassul.us wildcard for
    # _acme-challenge.c3gsm, which makes lego pick the lassul.us zone
    dnsResolver = "ns1.lassul.us:53";
    environmentFile = config.secrets.store.knot-acme-review.files."lego.env".path;
    group = config.services.nginx.group;
  };

  services.nginx.virtualHosts.${common.domain} = {
    serverAliases = [ "*.${common.domain}" ];
    useACMEHost = common.domain;
    forceSSL = true;
    locations = {
      # the Host header picks the instance in the backend's Caddyfile
      "/" = {
        recommendedProxySettings = true;
        proxyWebsockets = true;
        proxyPass = "http://${backend}:${toString common.port}";
        extraConfig = ''
          auth_request /oauth2/auth;
          error_page 401 = @login;
          proxy_buffering off;
          proxy_read_timeout 1h;
          proxy_connect_timeout 5s;
          client_max_body_size 100M;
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
      "@login".return = "307 https://${common.domain}/oauth2/start?rd=https://$host$request_uri";
    };
  };

  # services.oauth2-proxy is single-instance and taken by assist.lassul.us
  lass.zitadel.projects.c3gsm = {
    access = "managed";
    apps.web = {
      redirectUris = [ "https://${common.domain}/oauth2/callback" ];
      envFile = {
        clientIdVariable = "OAUTH2_PROXY_CLIENT_ID";
        clientSecretVariable = "OAUTH2_PROXY_CLIENT_SECRET";
      };
    };
  };
  systemd.services.c3gsm-staging-oauth2-proxy = {
    description = "*.${common.domain} login (id.lassul.us)";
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
        "--redirect-url=https://${common.domain}/oauth2/callback"
        "--http-address=${oauth2Proxy}"
        # who may log in is the project's grants
        "--email-domain=*"
        "--cookie-domain=.${common.domain}"
        "--whitelist-domain=.${common.domain}"
        "--cookie-name=_c3gsm_oauth2"
        "--cookie-secret-file=%d/cookie-secret"
        "--cookie-secure=true"
        "--skip-provider-button=true"
      ];
      EnvironmentFile = config.lass.zitadel.projects.c3gsm.apps.web.envFile.path;
      LoadCredential = "cookie-secret:${
        config.secrets.store.c3gsm-staging-oauth2-proxy.files."cookie-secret".path
      }";
      DynamicUser = true;
      Restart = "on-failure";
      # id.lassul.us answers 502 while zitadel restarts (same switch); the
      # default 100 ms gave up after 5 tries within 1 s (start-limit-hit)
      RestartSec = "5s";
      CapabilityBoundingSet = "";
      NoNewPrivileges = true;
      PrivateDevices = true;
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
      ];
      RestrictNamespaces = true;
      LockPersonality = true;
      SystemCallArchitectures = "native";
    };
  };
  secrets.store.c3gsm-staging-oauth2-proxy = {
    files."cookie-secret" = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "c3gsm-staging-oauth2-proxy";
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
}
