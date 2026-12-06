# The public side of Helios (common.nix): TLS ends here, Helios runs on
# the host. The zone's wildcard already points the name here.
{ self, ... }:
let
  common = import ./common.nix;
  host = self.inputs.kartei.hosts.${common.host}.nets.retiolum.ip4.addr;
in
{
  services.nginx.virtualHosts.${common.domain} = {
    enableACME = true;
    forceSSL = true;
    locations."/" = {
      proxyPass = "http://${host}:${toString common.port}";
      recommendedProxySettings = true;
      extraConfig = ''
        proxy_connect_timeout 5s;
        # voter files
        client_max_body_size 10m;
      '';
    };
  };
}
