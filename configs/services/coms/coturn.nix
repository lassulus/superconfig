{
  config,
  lib,
  ...
}:
let
  domain = "turn.lassul.us";
  minPort = 49152;
  maxPort = 49999;
  ip4 = "95.217.192.59";
  ip6 = "2a01:4f9:4a:4f1a::2";
in
{
  lass.ports = {
    ${toString config.services.coturn.listening-port} = "coturn";
    ${toString config.services.coturn.tls-listening-port} = "coturn-tls";
  }
  // lib.genAttrs (map toString (lib.range minPort maxPort)) (port: "coturn-relay-${port}");

  # STUN/TURN for jitsi.lassul.us and the browser sessions
  # (configs/services/browser-sessions/proxy.nix). Clients get the servers
  # and short-lived credentials (TURN REST, HMAC over the shared secret)
  # from Prosody's mod_external_services (XEP-0215), see the prosody block
  # below, and from the browser-sessions gateway.
  secrets.store.coturn = {
    # coturn's preStart (as turnserver), prosody and the browser-sessions
    # gateway get it via LoadCredential.
    files.secret = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "coturn";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.pwgen
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            pwgen -s 64 1 | tr -d '\n' > "$out"/secret
          '';
        }
      );
  };
  systemd.services.coturn.serviceConfig.LoadCredential = [
    "secret:${config.secrets.store.coturn.files.secret.path}"
  ];

  services.coturn = {
    enable = true;
    realm = domain;
    use-auth-secret = true;
    static-auth-secret-file = "/run/credentials/coturn.service/secret";
    cert = "/var/lib/acme/${domain}/fullchain.pem";
    pkey = "/var/lib/acme/${domain}/key.pem";
    min-port = minPort;
    max-port = maxPort;
    no-cli = true;
    # Only the public addresses, otherwise coturn hands out relay candidates
    # on internal ones (10.233.x.1, retiolum).
    listening-ips = [
      ip4
      ip6
    ];
    relay-ips = [
      ip4
      ip6
    ];
    # Never relay into local or overlay networks (retiolum 10.243.0.0/16 and
    # 42::/16, yggdrasil 200::/7).
    extraConfig = ''
      no-multicast-peers
      denied-peer-ip=0.0.0.0-0.255.255.255
      denied-peer-ip=10.0.0.0-10.255.255.255
      denied-peer-ip=10.243.0.0-10.243.255.255
      denied-peer-ip=100.64.0.0-100.127.255.255
      denied-peer-ip=127.0.0.0-127.255.255.255
      denied-peer-ip=169.254.0.0-169.254.255.255
      denied-peer-ip=172.16.0.0-172.31.255.255
      denied-peer-ip=192.168.0.0-192.168.255.255
      denied-peer-ip=::1
      denied-peer-ip=fc00::-fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff
      denied-peer-ip=fe80::-febf:ffff:ffff:ffff:ffff:ffff:ffff:ffff
      denied-peer-ip=42::-42:ffff:ffff:ffff:ffff:ffff:ffff:ffff
      denied-peer-ip=200::-3ff:ffff:ffff:ffff:ffff:ffff:ffff:ffff
    '';
  };

  # nginx fetches the cert, coturn reads it through its own group.
  services.nginx.virtualHosts.${domain}.enableACME = true;
  security.acme.certs.${domain} = {
    group = "turnserver";
    reloadServices = [ "coturn.service" ];
  };
  users.groups.turnserver.members = [ "nginx" ];

  # turns: on 443 too, for networks that let only HTTPS out. nginx's stream
  # module takes 443 and splits by SNI without terminating TLS: this name to
  # coturn's TLS port, everything else to the HTTPS vhosts, which listen on
  # a unix socket instead. The PROXY protocol carries the client's address
  # to them, real_ip makes it $remote_addr again (logs, limit_req, the
  # proxied apps' X-Forwarded-For). coturn cannot read it, so a second hop
  # drops it: coturn sees its own address as the client's, which only shows
  # in its logs and in the STUN mapped address it hands out.
  services.nginx = {
    defaultListen = [
      {
        addr = "0.0.0.0";
        ssl = false;
      }
      {
        addr = "[::0]";
        ssl = false;
      }
      {
        addr = "unix:/run/nginx/https.sock";
        ssl = true;
        proxyProtocol = true;
      }
    ];
    commonHttpConfig = ''
      set_real_ip_from unix:;
      real_ip_header proxy_protocol;
    '';
    streamConfig = ''
      map $ssl_preread_server_name $https_upstream {
        ${domain} unix:/run/nginx/turns.sock;
        default unix:/run/nginx/https.sock;
      }
      server {
        listen 0.0.0.0:${toString config.lass.servicePorts.nginx-https};
        listen [::0]:${toString config.lass.servicePorts.nginx-https};
        ssl_preread on;
        proxy_protocol on;
        proxy_pass $https_upstream;
        # idle connections may stay as long as the vhosts let them (up to
        # proxy_read_timeout 1d), not the stream default of 10m
        proxy_timeout 1d;
      }
      server {
        listen unix:/run/nginx/turns.sock proxy_protocol;
        proxy_pass ${ip4}:${toString config.lass.servicePorts.coturn-tls};
        proxy_timeout 1d;
      }
    '';
  };

  # coturn may relay to this host's own addresses (the forwarded browser
  # sessions' ports are rewritten to the backends before this, see
  # services.browser-sessions-forward), which would reach every service
  # listening here past the firewall. From the relay ports only to the
  # bridge and to other relays.
  networking.nftables.tables.coturn-local-peers = {
    family = "inet";
    content = ''
      chain output {
        type filter hook output priority filter; policy accept;
        # coturn by uid: the ruleset check at build time has no such user
        meta skuid ${toString config.users.users.turnserver.uid} ct state new meta l4proto { tcp, udp } th sport ${toString minPort}-${toString maxPort} fib daddr type local jump local-peer
      }
      chain local-peer {
        th dport ${toString minPort}-${toString maxPort} accept
        udp dport ${toString config.lass.servicePorts.jitsi-videobridge} accept
        tcp dport ${toString config.lass.servicePorts.jitsi-videobridge-tcp} accept
        reject
      }
    '';
  };

  services.prosody.virtualHosts.${config.services.jitsi-meet.hostName}.extraConfig = ''
    external_service_secret = Credential("coturn-secret")
    external_services = {
      { type = "stun", host = "${domain}", port = ${toString config.lass.servicePorts.coturn} },
      { type = "turn", host = "${domain}", port = ${toString config.lass.servicePorts.coturn}, transport = "udp", secret = true, ttl = 86400, algorithm = "turn" },
      { type = "turn", host = "${domain}", port = ${toString config.lass.servicePorts.coturn}, transport = "tcp", secret = true, ttl = 86400, algorithm = "turn" },
      { type = "turns", host = "${domain}", port = ${toString config.lass.servicePorts.coturn-tls}, transport = "tcp", secret = true, ttl = 86400, algorithm = "turn" },
    }
  '';
  systemd.services.prosody.serviceConfig.LoadCredential = [
    "coturn-secret:${config.secrets.store.coturn.files.secret.path}"
  ];

  networking.firewall.allowedTCPPorts = [
    config.lass.servicePorts.coturn
    config.lass.servicePorts.coturn-tls
  ];
  networking.firewall.allowedUDPPorts = [
    config.lass.servicePorts.coturn
    config.lass.servicePorts.coturn-tls
  ];
  networking.firewall.allowedTCPPortRanges = [
    {
      from = minPort;
      to = maxPort;
    }
  ];
  networking.firewall.allowedUDPPortRanges = [
    {
      from = minPort;
      to = maxPort;
    }
  ];
}
