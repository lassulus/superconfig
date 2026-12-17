# go.r: named redirects (go links, tools/go-links). go.r/<name> goes to the
# link's URL, the rest of the path and the query are appended:
# go.r/wiki/Foo?x=1 -> http://wiki.r/Foo?x=1. go.r/ is the page to search
# and add them, or `curl -d url=http://wiki.r http://go.r/wiki`. No login:
# anyone on retiolum can add a link, but a name that is taken stays with its
# URL. To change or remove one, edit /var/lib/go-links/<name>.
{
  config,
  lib,
  pkgs,
  self,
  ...
}:
let
  # links nobody can take: they win over created ones of the same name
  fixed = {
    c = "http://c.r";
    flix = "http://flix.r";
    p = "http://p.r";
    radio = "http://radio.r";
    wiki = "http://wiki.r";
  };

  port = config.lass.servicePorts.go-links;
in
{
  lass.ports."8731" = "go-links";
  lass.backup.state.go-links.folders = [ "/var/lib/go-links" ];

  services.nginx.virtualHosts."go.r" = {
    serverAliases = [ "go" ];
    # nginx listens on the public addresses too, and the name is no
    # secret: only retiolum's networks get an answer. Without a URI in
    # proxy_pass the request goes on as it was sent.
    locations."/".extraConfig = ''
      allow 10.243.0.0/16;
      allow 42::/16;
      deny all;
      client_max_body_size 8k;
      proxy_set_header Host $host;
      proxy_pass http://127.0.0.1:${toString port};
    '';
  };

  systemd.services.go-links = {
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    serviceConfig = {
      ExecStart = lib.escapeShellArgs [
        (lib.getExe self.packages.${pkgs.stdenv.hostPlatform.system}.go-links)
        "-listen=127.0.0.1:${toString port}"
        "-links=/var/lib/go-links"
        "-fixed=${pkgs.writeText "go-links-fixed.json" (builtins.toJSON fixed)}"
      ];
      Restart = "on-failure";
      User = "go-links";
      Group = "go-links";
      StateDirectory = "go-links";
      StateDirectoryMode = "0700";
      CapabilityBoundingSet = "";
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      NoNewPrivileges = true;
      PrivateDevices = true;
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
      ];
      SystemCallFilter = [ "@system-service" ];
    };
  };
  users.users.go-links = {
    isSystemUser = true;
    group = "go-links";
  };
  users.groups.go-links = { };

  networking.firewall.interfaces.retiolum.allowedTCPPorts = [ config.lass.servicePorts.nginx-http ];
}
