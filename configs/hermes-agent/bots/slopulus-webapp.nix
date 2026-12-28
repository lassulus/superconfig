# The Hermes Webapp (Hermes Desktop in a browser) of slopulus at
# https://hermes.lassul.us, for its GPT-Live voice chat (voice settings in
# slopulus.nix). The gateway serves it on loopback; the nginx below forwards
# to it from retiolum, where neoprism ends TLS (configs/hermes-webapp-proxy.nix).
#
# SECURITY: the Webapp drives slopulus with all its tools. public_url turns on
# the dashboard sign-in although the bind is loopback; the only provider is
# id.lassul.us (dashboard_auth/self_hosted), and the Zitadel project admits
# only lass. Hermes has no user allow-list of its own.
{ config, lib, ... }:
let
  domain = "hermes.lassul.us";
  port = config.lass.servicePorts.hermes-webapp;
  proxyPort = config.lass.servicePorts.hermes-webapp-proxy;
in
{
  lass.ports = {
    "9120" = "hermes-webapp";
    "9121" = "hermes-webapp-proxy";
  };

  services.hermes-agent.settings.webapp = {
    enabled = true;
    host = "127.0.0.1";
    inherit port;
    public_url = "https://${domain}";
  };
  # HERMES_DASHBOARD_OIDC_CLIENT_ID comes from hermes-env (slopulus.nix).
  services.hermes-agent.environment = {
    HERMES_DASHBOARD_OIDC_ISSUER = "https://id.lassul.us";
    # offline_access gets a refresh token; without one the sign-in ends with
    # the ID token after 12 hours.
    HERMES_DASHBOARD_OIDC_SCOPES = "openid profile email offline_access";
  };

  # Client id of the public PKCE app hermes/web, which Zitadel creates on
  # neoprism. The prompt value is stored once as a file.
  secrets.store.hermes-webapp-oidc = {
    prompts.client-id.description = "Client id of the Zitadel app hermes/web (CLIENT_ID in /var/lib/zitadel-apps/hermes-web.env on neoprism)";
    files.client-id = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "hermes-webapp-oidc";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            cat "$prompts/client-id" > "$out/client-id"
          '';
        }
      );
  };

  # neoprism's proxy (recommendedProxySettings) sets X-Forwarded-Proto/-For/
  # -Host; they pass through unchanged, and the gateway trusts them from
  # loopback. The Webapp talks over WebSockets, which the gateway does not
  # ping on a loopback bind, hence the long timeouts.
  services.nginx.virtualHosts.${domain} = {
    listen = [
      {
        addr = "0.0.0.0";
        port = proxyPort;
      }
      {
        addr = "[::]";
        port = proxyPort;
      }
    ];
    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString port}";
      proxyWebsockets = true;
      extraConfig = ''
        proxy_set_header Host $host;
        proxy_read_timeout 1h;
        proxy_send_timeout 1h;
        proxy_buffering off;
      '';
    };
  };

  # Only retiolum, for neoprism's proxy.
  networking.firewall.interfaces.retiolum.allowedTCPPorts = [ proxyPort ];
}
