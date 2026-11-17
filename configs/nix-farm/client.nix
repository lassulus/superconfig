{
  config,
  lib,
  self,
  ...
}:
# The build farm (common.nix) as remote builder (NixOS; barnacle has
# machines/barnacle/nix-farm-client.nix): nix-daemon's build hook sends
# x86_64-linux builds to farm.lassul.us with this machine's client
# certificate (CN client-<machine>, role trusted on the nodes). The grpc://
# plugin finds client.crt/client.key in /var/lib/nix-grpc-store by itself,
# also for
#   nix build --store grpc://farm.lassul.us:50051 --eval-store auto ...
let
  common = import ./common.nix;
  files = [
    "client.crt"
    "client.key"
  ];
  client = config.secrets.store.nix-farm-client.files;
in
{
  imports = [
    # the plugin, it only sets nix.settings.plugin-files
    "${self.inputs.nix-grpc-store}/nixos/client.nix"
    ./ca.nix
  ];

  programs.nix-grpc-store.enable = true;

  secrets.store.nix-farm-client = {
    dependencies = [ "nix-farm-ca" ];
    files = lib.genAttrs files (_: { });
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "nix-farm-client";
          runtimeInputs = [ pkgs.openssl ];
          excludeShellChecks = [ "SC2154" ];
          text = common.issue {
            name = "client";
            cn = "client-${config.clan.core.settings.machine.name}";
            usage = "clientAuth";
          };
        }
      );
  };

  # The secrets are root-only: copies readable by wheel (the users running
  # nix) and root (nix-daemon's build hook) in /run, linked to where the
  # plugin looks
  system.activationScripts.nix-farm-client = lib.stringAfter [ "setupSecrets" "users" ] (
    lib.concatMapStrings (f: ''
      install -D -m 0440 -g wheel ${client.${f}.path} /run/nix-grpc-store/${f}
    '') files
  );
  systemd.tmpfiles.rules = [
    "d /var/lib/nix-grpc-store 0755 root root -"
  ]
  ++ map (f: "L+ /var/lib/nix-grpc-store/${f} - - - - /run/nix-grpc-store/${f}") files;

  nix.distributedBuilds = true;
  nix.buildMachines = [
    {
      # system=: envoy sends the uploaded inputs to an x86_64-linux builder
      hostName = "grpc://${common.domain}:${toString common.port}?system=x86_64-linux";
      protocol = null;
      systems = [ "x86_64-linux" ];
      supportedFeatures = [
        "benchmark"
        "big-parallel"
        "kvm"
        "nixos-test"
      ];
      maxJobs = 32;
      speedFactor = 2;
    }
  ];
}
