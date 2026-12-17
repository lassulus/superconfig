{
  config,
  options,
  lib,
  modulesPath,
  pkgs,
  self,
  ...
}:
# tribuchet worker (https://github.com/Mic92/tribuchet) for the hub on
# Mic92's eve: nixbot.thalheim.io's builds of the host's system run here.
# The worker dials the hub over mTLS: ca-cert is the hub's CA (copied from
# TUM-DSE/doctor-cluster-config modules/tribuchet/ca.crt), the client
# certificate tribuchet/<host>.crt is Mic92's CA's signature of the CSR the
# generator below commits (vars/per-machine/<host>/tribuchet-worker/csr).
# Until that file is committed only the generator runs.
#
# NixOS runs it as a flakelet (https://github.com/Mic92/flakelet), like
# Mic92's TUM workers: the machine evaluates github:Mic92/tribuchet against
# its own nixpkgs and updates it daily, without a deploy from here.
# flakelet has no nix-darwin support, so darwin uses tribuchet's module,
# updated with flake.lock.
#
# Trust: the worker imports eve's build inputs unsigned into this host's
# store (it is a trusted user of nix-daemon), as TUM's workers do.
let
  common = import ./common.nix;
  name = config.networking.hostName;
  cert = ./tribuchet + "/${name}.crt";
  # options (and pkgs) are not available to imports; NixOS' modulesPath is
  # nixpkgs' nixos/modules, nix-darwin's its own modules
  nixosImport = lib.hasSuffix "/nixos/modules" (toString modulesPath);
  nixos = options ? systemd.tmpfiles;
  key = config.secrets.store.tribuchet-worker.files.key.path;
  # worker.toml
  worker = {
    hub = "https://eve.thalheim.io:7437";
    # only the native system: no linux-builder VM or Rosetta
    systems = [ pkgs.stdenv.hostPlatform.system ];
    max-log-size = 64 * 1024 * 1024;
    ca-cert = "${./tribuchet/ca.crt}";
    cert = "${cert}";
    # TUM's policy for fixed-output builds: no LAN or retiolum, only
    # the ports nixpkgs fetchers use; first match wins. Enforced on
    # Linux only (user-mode NAT), darwin FODs get the host network.
    fod-network = {
      default = "deny";
      rules = [
        {
          action = "deny";
          dst = "private"; # incl. retiolum ULA
        }
        {
          action = "allow";
          proto = "tcp";
          dst = "any";
          ports = [
            "80" # http
            "443" # https
            "22" # git+ssh, fetchsvnssh, anoncvs
            "9418" # git://
            "3690" # svn://
            "873" # rsync
          ];
        }
        {
          action = "allow";
          proto = "udp";
          dst = "any";
          ports = [ "443" ]; # http3
        }
      ];
    };
  };
in
{
  imports = [
    (
      if nixosImport then
        self.inputs.flakelet.nixosModules.flakelet
      else
        self.inputs.tribuchet.darwinModules.default
    )
  ];

  config = lib.mkMerge [
    {
      secrets.store.tribuchet-worker = {
        files.key = { };
        # sent to Mic92, whose CA signs it into tribuchet/<host>.crt
        files.csr.backend = "in_repo";
        generate =
          { pkgs, ... }:
          lib.getExe (
            pkgs.writeShellApplication {
              name = "tribuchet-worker";
              runtimeInputs = [ pkgs.openssl ];
              excludeShellChecks = [ "SC2154" ];
              text = ''
                openssl ecparam -genkey -name prime256v1 -noout -out "$out/key"
                openssl req -new -key "$out/key" -subj "/CN=${name}.lassul.us" -out "$out/csr"
              '';
            }
          );
      };
    }

    (lib.mkIf (builtins.pathExists cert) (
      if nixos then
        {
          # atlas (16 threads, 30 GiB): 2 builds of at most 8 GiB next to
          # games and the farm; the worker runs at most one build per agent
          services.flakelets = {
            enable = true;
            services.tribuchet-worker = {
              flake = "github:Mic92/tribuchet";
              output = "flakelets.worker";
              autoUpdate.enable = true;
              settings = {
                keyFile = key;
                agents = 2;
                worker = worker // {
                  build-memory-max-bytes = 8 * 1024 * 1024 * 1024;
                };
              };
            };
          };
          # the worker imports build inputs through the nix-daemon unsigned
          nix.settings.trusted-users = [ "tribuchet" ];
          # the farm's lowest priority, as builder.nix gives nix-grpc-daemon;
          # the builds run in the agents' cgroups. Drop-ins for the units
          # flakelet links into /run/systemd/system.
          systemd.packages =
            map
              (
                unit:
                pkgs.writeTextDir "etc/systemd/system/${unit}.d/lowest.conf" (
                  lib.generators.toINI { } {
                    Service = common.lowest // {
                      CPUSchedulingPolicy = "idle";
                      IOSchedulingClass = "idle";
                    };
                  }
                )
              )
              [
                "tribuchet-worker.service"
                "tribuchet-worker-agent@.service"
              ];
        }
      else
        {
          # hephaestus (8 cores, 16 GB): half go to the linux-builder VM,
          # the farm builds here too. One agent user per job.
          services.tribuchet-worker = {
            enable = true;
            settings = worker // {
              max-jobs = 2;
              key = "${config.services.tribuchet-worker.stateDir}/worker.key";
              # Seatbelt profile like nix.settings.sandbox (hephaestus)
              sandbox = true;
            };
          };
          # after the module's preActivation, which creates the state dir
          system.activationScripts.preActivation.text = lib.mkAfter ''
            install -m 0400 -o ${toString config.services.tribuchet-worker.uid} ${key} ${config.services.tribuchet-worker.settings.key}
          '';
        }
    ))
  ];
}
