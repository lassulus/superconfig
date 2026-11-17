{
  config,
  lib,
  pkgs,
  self,
  ...
}:
# The build farm (configs/nix-farm/common.nix) as remote builder, like
# configs/nix-farm/client.nix on NixOS, with clan vars: nix-daemon's build
# hook sends x86_64-linux builds to farm.lassul.us with barnacle's client
# certificate (CN client-barnacle, role trusted on the nodes). The grpc://
# plugin finds client.crt/client.key in /var/lib/nix-grpc-store by itself,
# also for
#   nix build --store grpc://farm.lassul.us:50051 --eval-store auto ...
let
  common = import ../../configs/nix-farm/common.nix;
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
  ];

  programs.nix-grpc-store.enable = true;

  # The farm's CA, shared with the NixOS machines' secrets.store entry
  # (configs/nix-farm/ca.nix): the same password store entries
  # (clan-vars/shared/nix-farm-ca). Nothing is deployed from here.
  clan.core.vars.generators.nix-farm-ca = {
    share = true;
    files."ca.key".deploy = false;
    files."ca.crt".deploy = false;
    runtimeInputs = [ pkgs.openssl ];
    script = ''
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -keyout "$out/ca.key" -out "$out/ca.crt" -days 3650 \
        -subj "/CN=nix-farm-ca" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "keyUsage=critical,keyCertSign,cRLSign"
    '';
  };

  # clan's /run/secrets installer is Linux-only, so these come in as
  # activation secrets (root-owned, below secretLocation) and are copied to
  # where the plugin looks by default, readable by the user running nix.
  # Skipped while the secrets have not been uploaded yet.
  clan.core.vars.generators.nix-farm-client = {
    dependencies = [ "nix-farm-ca" ];
    files = lib.genAttrs files (_: {
      neededFor = "activation";
    });
    runtimeInputs = [ pkgs.openssl ];
    script = common.issue {
      name = "client";
      cn = "client-${config.clan.core.settings.machine.name}";
      usage = "clientAuth";
    };
  };
  system.activationScripts.postActivation.text = ''
    install -d -m 0755 /var/lib/nix-grpc-store
  ''
  + lib.concatMapStrings (f: ''
    if [ -e ${client.${f}.path} ]; then
      install -m 0400 -o ${config.system.primaryUser} ${client.${f}.path} /var/lib/nix-grpc-store/${f}
    fi
  '') files;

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
