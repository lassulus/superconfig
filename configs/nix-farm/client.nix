{
  config,
  lib,
  options,
  pkgs,
  self,
  ...
}:
# The build farm (common.nix) as remote builder, for NixOS and nix-darwin:
# nix-daemon's build hook sends x86_64-linux builds to farm.lassul.us with
# this machine's client certificate (CN client-<machine>, role trusted on the
# nodes). The grpc:// plugin finds client.crt/client.key in
# /var/lib/nix-grpc-store by itself, also for
#   nix build --store grpc://farm.lassul.us:50051 --eval-store auto ...
let
  common = import ./common.nix;
  files = [
    "client.crt"
    "client.key"
  ];
  client = config.clan.core.vars.generators.nix-farm-client.files;
in
{
  imports = [
    # The plugin; it only sets nix.settings.plugin-files, so it works on
    # nix-darwin as it is.
    "${self.inputs.nix-grpc-store}/nixos/client.nix"
    ./ca.nix
  ];

  config = lib.mkMerge [
    {
      programs.nix-grpc-store.enable = true;

      clan.core.vars.generators.nix-farm-client = {
        dependencies = [ "nix-farm-ca" ];
        runtimeInputs = [ pkgs.openssl ];
        script = common.issue {
          name = "client";
          cn = "client-${config.clan.core.settings.machine.name}";
          usage = "clientAuth";
        };
      };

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
          # before barnacle's rosetta-builder, which emulates x86_64-linux
          speedFactor = 2;
        }
      ];
    }

    # Branch on options, not pkgs: the latter recurses through the attr names.
    (lib.optionalAttrs (options ? system.primaryUser) {
      # clan's /run/secrets installer is Linux-only, so these come in as
      # activation secrets (root-owned, below secretLocation) and are copied
      # to where the plugin looks by default, readable by the user running
      # nix. Skipped while the secrets have not been uploaded yet.
      clan.core.vars.generators.nix-farm-client.files = lib.genAttrs files (_: {
        neededFor = "activation";
      });
      system.activationScripts.postActivation.text = ''
        install -d -m 0755 /var/lib/nix-grpc-store
      ''
      + lib.concatMapStrings (f: ''
        if [ -e ${client.${f}.path} ]; then
          install -m 0400 -o ${config.system.primaryUser} ${client.${f}.path} /var/lib/nix-grpc-store/${f}
        fi
      '') files;
    })

    (lib.optionalAttrs (options ? systemd.tmpfiles) {
      # readable by wheel (the users running nix) and root (nix-daemon's
      # build hook), linked to where the plugin looks
      clan.core.vars.generators.nix-farm-client.files = lib.genAttrs files (_: {
        group = "wheel";
        mode = "0440";
      });
      systemd.tmpfiles.rules = [
        "d /var/lib/nix-grpc-store 0755 root root -"
      ]
      ++ map (f: "L+ /var/lib/nix-grpc-store/${f} - - - - ${client.${f}.path}") files;
    })
  ];
}
