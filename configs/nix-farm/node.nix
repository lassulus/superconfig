{
  config,
  options,
  lib,
  pkgs,
  self,
  ...
}:
# nix-grpc-daemon as a node of the build farm (common.nix), what the
# scheduler (scheduler.nix) and the builders (builder.nix) share. Listens on
# retiolum only: envoy and the builders reach the nodes there. On nix-darwin
# (builder-darwin.nix) launchd runs it as the user nix-grpc-daemon.
let
  common = import ./common.nix;
  name = config.networking.hostName;
  ip = self.inputs.kartei.hosts.${name}.nets.retiolum.ip4.addr;
  port = toString common.nodePort;
  cachePub = self + "/vars/per-machine/neoprism/nix-cache-signing/key.pub/value";
  nixos = options ? systemd.tmpfiles;
  files = [
    "node.crt"
    "node.key"
    "ca.crt"
  ];
  creds = if nixos then "/run/credentials/nix-grpc-daemon.service" else "/var/lib/nix-grpc-daemon";
in
{
  imports = [
    self.inputs.nix-grpc-store.nixosModules.server
    ./ca.nix
  ];

  config = lib.mkMerge [
    {
      # The node's certificate: its server certificate towards envoy and, on the
      # scheduler, towards the builders, which dial its retiolum address; its
      # client certificate towards the scheduler and niks3.
      secrets.store.nix-farm-node = {
        dependencies = [ "nix-farm-ca" ];
        files."node.key" = { };
        # certificates are public: in the store, readable by nginx and every
        # LoadCredential user without any permission setup
        files."node.crt".backend = "in_repo";
        files."ca.crt".backend = "in_repo";
        generate =
          { pkgs, ... }:
          lib.getExe (
            pkgs.writeShellApplication {
              name = "nix-farm-node";
              runtimeInputs = [
                pkgs.coreutils
                pkgs.openssl
              ];
              excludeShellChecks = [ "SC2154" ];
              text =
                common.issue {
                  name = "node";
                  cn = "worker-${name}";
                  san = "IP:${ip}";
                  usage = "serverAuth,clientAuth";
                }
                + ''
                  cp "$in/nix-farm-ca/ca.crt" "$out/ca.crt"
                '';
            }
          );
      };

      services.nix-grpc-daemon = {
        enable = true;
        listen = "[::]:${port}";
        advertise = "${ip}:${port}";
        # a farm node keeps its connections open, it is never idle
        idleTimeout = null;
        # gRPC's certificate file watcher takes mtime 0 for a failed stat and
        # never loads the key pair, and /run/secrets is unpacked with mtime 0.
        # systemd credentials are copies with a real mtime, on nix-darwin the
        # activation copies them.
        tls = {
          certFile = "${creds}/node.crt";
          keyFile = "${creds}/node.key";
          clientCaFile = "${creds}/ca.crt";
        };
        # envoy (scheduler.nix) forwards the client's certificate subject or
        # token
        trustedProxies = [ "lb-*" ];
        accessRules = [
          # the builders' sessions with the scheduler
          {
            cn = "worker-*";
            role = "trusted";
          }
          # envoy reads the builder list from the scheduler
          {
            cn = "lb-*";
            role = "trusted";
          }
          # remote builder (client.nix): the build hook uploads the unsigned
          # paths it built locally
          {
            cn = "client-*";
            role = "trusted";
          }
        ];
        # CI's machine builds (.github/workflows/ci.yml, also for tangled.org PR
        # rounds): `nix build --store grpc://… --eval-store auto` with the job's
        # GitHub OIDC token, audience https://farm.lassul.us. `write` requests
        # builds and imports only content-addressed or signed paths, so a PR
        # cannot plant paths in the builders' stores, and through them in
        # cache.lassul.us.
        oidc.providers.github = {
          issuer = "https://token.actions.githubusercontent.com";
          audience = "https://${common.domain}";
          bound_claims = {
            repository = [ "lassulus/superconfig" ];
            job_workflow_ref = [ "lassulus/superconfig/.github/workflows/ci.yml@refs/heads/master" ];
          };
          scopes = [ "write" ];
        };
        # nixbot's builds of git.lassul.us repositories, PRs included
        # (configs/services/nixbot): an ID token per build, the same role.
        # Effects could get tokens for this audience too, effect = build
        # keeps them out.
        oidc.providers.nixbot = {
          issuer = "https://ci.lassul.us";
          audience = "https://${common.domain}";
          bound_claims.effect = [ "build" ];
          scopes = [ "write" ];
        };
        niks3 = {
          package = self.inputs.niks3.packages.${pkgs.stdenv.hostPlatform.system}.niks3;
          inherit (common) cacheUrl;
          publicKeys = [ (lib.removeSuffix "\n" (builtins.readFile cachePub)) ];
        };
      };
    }

    (
      if nixos then
        {
          lass.ports.${port} = "nix-grpc-daemon";
          networking.firewall.interfaces.retiolum.allowedTCPPorts = [
            config.lass.servicePorts.nix-grpc-daemon
          ];

          systemd.services.nix-grpc-daemon.serviceConfig.LoadCredential = map (
            f: "${f}:${config.secrets.store.nix-farm-node.files.${f}.path}"
          ) files;
        }
      else
        {
          # after the users and launchd steps: the daemon, started without
          # them, exits and launchd restarts it
          system.activationScripts.postActivation.text = ''
            install -d -m 0700 -o nix-grpc-daemon ${creds}
          ''
          + lib.concatMapStrings (f: ''
            install -m 0400 -o nix-grpc-daemon ${
              config.secrets.store.nix-farm-node.files.${f}.path
            } ${creds}/${f}
          '') files;
        }
    )
  ];
}
