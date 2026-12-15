let
  domain = "watch.lassul.us";
in
{
  # Public door to the context service of lass's Garmin watch face on
  # coaxmetal (machines/coaxmetal/watch-context.nix): TLS ends here, the
  # service checks the watch token itself. The watch polls every 5 minutes
  # through the phone; coaxmetal can be asleep or off the mesh, so connect
  # fails fast.
  services.nginx.virtualHosts.${domain} = {
    enableACME = true;
    forceSSL = true;
    locations."/" = {
      recommendedProxySettings = true;
      # lass.ports of machines/coaxmetal/watch-context.nix
      proxyPass = "http://coaxmetal.r:9122";
      extraConfig = ''
        proxy_connect_timeout 5s;
      '';
    };
  };
}
