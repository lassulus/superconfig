{
  config,
  lib,
  self,
  pkgs,
  ...
}:
# The build farm's scheduler and balancer (common.nix), next to niks3
# (configs/nix-cache.nix): nix-grpc-daemon with only the scheduler role, so
# this machine never builds, and envoy, public at farm.lassul.us. Builders
# register with the scheduler over retiolum; envoy learns them from it and
# routes each build to the builder the scheduler picked.
let
  common = import ./common.nix;
  name = config.networking.hostName;
  vars = config.secrets.store;
  acme = config.security.acme.certs.${common.domain}.directory;
  creds = "/run/credentials/envoy.service";
in
{
  imports = [
    ./node.nix
    self.inputs.nix-grpc-store.nixosModules.lb
  ];

  services.nix-grpc-daemon = {
    roles = [ "scheduler" ];
    # niks3 holds the scheduler lock in its Postgres and answers which
    # outputs cache.lassul.us has already
    niks3 = {
      url = "http://${config.services.niks3.httpAddr}";
      tokenFile = "/run/credentials/nix-grpc-daemon.service/niks3-token";
    };
  };
  systemd.services.nix-grpc-daemon.serviceConfig.LoadCredential = [
    "niks3-token:${vars.niks3.files."api-token".path}"
  ];

  # niks3 takes uploads from the builders' node certificates (node.nix)
  services.niks3.nginx.mtls = {
    enable = true;
    clientCAFile = vars.nix-farm-node.files."ca.crt".path;
    boundSubjects = [ "CN=worker-*" ];
  };

  # envoy's client certificate towards the nodes
  secrets.store.nix-farm-lb = {
    dependencies = [ "nix-farm-ca" ];
    files."lb.key" = { };
    files."lb.crt".backend = "in_repo";
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "nix-farm-lb";
          runtimeInputs = [ pkgs.openssl ];
          excludeShellChecks = [ "SC2154" ];
          text = common.issue {
            name = "lb";
            cn = "lb-${name}";
            usage = "clientAuth";
          };
        }
      );
  };

  lass.ports.${toString common.port} = "nix-farm-lb";
  networking.firewall.allowedTCPPorts = [ config.lass.servicePorts.nix-farm-lb ];

  services.nix-grpc-farm-lb = {
    enable = true;
    listen = "[::]:${toString common.port}";
    systems = [ "x86_64-linux" ];
    scheduler = config.services.nix-grpc-daemon.advertise;
    # Clients verify farm.lassul.us with the system CAs. Client certificates
    # (client.nix) are verified here and their subject is passed on to the
    # nodes, tokens are passed on as they are.
    tls = {
      certFile = "${creds}/fullchain.pem";
      keyFile = "${creds}/key.pem";
      clientCaFile = "${creds}/ca.crt";
      upstream = {
        certFile = "${creds}/lb.crt";
        keyFile = "${creds}/lb.key";
        caFile = "${creds}/ca.crt";
      };
    };
  };

  # envoy runs as a DynamicUser, so it gets its files as credentials; a
  # renewed certificate restarts it, the clients retry.
  security.acme.certs.${common.domain} = {
    webroot = "/var/lib/acme/acme-challenge";
    reloadServices = [ "envoy.service" ];
  };
  systemd.services.envoy = {
    wants = [ "acme-${common.domain}.service" ];
    after = [ "acme-${common.domain}.service" ];
    serviceConfig.LoadCredential = [
      "fullchain.pem:${acme}/fullchain.pem"
      "key.pem:${acme}/key.pem"
      "ca.crt:${vars.nix-farm-node.files."ca.crt".path}"
      "lb.crt:${vars.nix-farm-lb.files."lb.crt".path}"
      "lb.key:${vars.nix-farm-lb.files."lb.key".path}"
    ];
    # The lb module closes a builder connection whose HTTP/2 ping is not
    # answered within 10 s. During a multi-GB upload the ping waits behind
    # the data for a builder writing at idle IO priority, so envoy cut big
    # uploads off. No option for it yet:
    # https://github.com/Mic92/nix-grpc-store/issues/537
    serviceConfig.ExecStart =
      let
        settings = config.services.envoy.settings;
        path = [
          "typed_extension_protocol_options"
          "envoy.extensions.upstreams.http.v3.HttpProtocolOptions"
          "explicit_http_config"
          "http2_protocol_options"
          "connection_keepalive"
          "timeout"
        ];
        relax =
          cluster:
          if lib.hasAttrByPath path cluster then
            lib.recursiveUpdate cluster (lib.setAttrByPath path "120s")
          else
            cluster;
        conf = (pkgs.formats.json { }).generate "envoy.json" (
          lib.recursiveUpdate settings {
            static_resources.clusters = map relax settings.static_resources.clusters;
          }
        );
      in
      lib.mkForce "${config.services.envoy.package}/bin/envoy -c ${conf}";
  };
}
