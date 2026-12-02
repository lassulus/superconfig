{
  # Public door to slopulus' Hermes Webapp on coaxmetal
  # (machines/coaxmetal/hermes-webapp.nix): TLS ends here, the nginx on
  # coaxmetal:9121 (retiolum) forwards to the gateway. The Webapp signs in
  # itself, against the Zitadel app below. WebSockets and long-lived
  # connections; coaxmetal can be asleep or off the mesh, so connect fails
  # fast.
  services.nginx.virtualHosts."hermes.lassul.us" = {
    enableACME = true;
    forceSSL = true;
    locations."/" = {
      recommendedProxySettings = true;
      proxyWebsockets = true;
      proxyPass = "http://coaxmetal.r:9121";
      extraConfig = ''
        proxy_read_timeout 1h;
        proxy_send_timeout 1h;
        proxy_buffering off;
        proxy_connect_timeout 5s;
      '';
    };
  };

  # Login to the Webapp (Hermes' dashboard_auth/self_hosted provider): a
  # public client with PKCE, only for lass. Its client id is in the envFile
  # and goes into the hermes-webapp-oidc var of coaxmetal.
  lass.zitadel.projects.hermes = {
    access = "declarative";
    users = [ "lass@lassul.us" ];
    apps.web = {
      redirectUris = [ "https://hermes.lassul.us/auth/callback" ];
      authMethod = "none";
    };
  };
}
