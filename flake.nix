{
  description = "lassulus superconfig";

  inputs = {
    # tracking nixos-unstable; if a bump lands an uncached firefox-devedition (beta channel
    # isn't channel-gating on Hydra) it builds from source. Check first: s firefox-devedition-watch
    # then pin a cached rev here if needed: github:nixos/nixpkgs/<rev>
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    # nixpkgs.url = "github:lassulus/nixpkgs/nixos-unstable";
    # nixpkgs.url = "path:/home/lass/tmp/nixpkgs-disk-debug";
    # nixpkgs.url = "git+file:/home/lass/src/nixpkgs";
    # nixpkgs.url = "git+file:/Users/lassulus/src/nixpkgs";

    nix-index-database.url = "github:nix-community/nix-index-database";
    nix-index-database.inputs.nixpkgs.follows = "nixpkgs";

    nixvim.url = "github:nix-community/nixvim";
    nixvim.inputs.nixpkgs.follows = "nixpkgs";

    # git.clan.lol is unreachable; use the GitHub mirrors.
    clan-core.url = "github:clan-lol/clan-core";
    # clan-core.url = "path:/Users/lassulus/src/clan/clan-core";
    # clan-core.url = "path:/home/lass/src/clan/clan-core";
    clan-core.inputs.nixpkgs.follows = "nixpkgs";
    clan-core.inputs.disko.follows = "disko";
    clan-core.inputs.nix-select.url = "github:clan-lol/nix-select";
    # data-mesher has no GitHub mirror. "" makes clan-core use this flake as
    # data-mesher; see the empty flake.nixosModules.data-mesher below.
    clan-core.inputs.data-mesher.follows = "";

    # Host database only (modules/retiolum/hosts.nix), on every platform.
    # The daemon is pkgs/tincr everywhere; barnacle imports tincr's own
    # darwin module below, not kartei's retiolum shim.
    kartei.url = "github:krebs/kartei";
    kartei.inputs.nixpkgs.follows = "nixpkgs";
    kartei.inputs.tincr.follows = "tincr";
    kartei.inputs.crane.follows = "tincr/crane";
    kartei.inputs.fenix.follows = "tincr/fenix";

    # Only for darwinModules.tincr (launchd plumbing); the package comes
    # from pkgs/tincr, which pins the same upstream branch.
    tincr.url = "github:Mic92/tincr";
    tincr.inputs.nixpkgs.follows = "nixpkgs";
    tincr.inputs.treefmt-nix.follows = "treefmt-nix";

    disko.url = "github:nix-community/disko";
    # disko.url = "path:/home/lass/src/disko/";
    disko.inputs.nixpkgs.follows = "nixpkgs";

    nixos-hardware.url = "github:nixos/nixos-hardware";
    nixos-hardware.inputs.nixpkgs.follows = "nixpkgs";

    nix-rosetta-builder.url = "github:cpick/nix-rosetta-builder";
    nix-rosetta-builder.inputs.nixpkgs.follows = "nixpkgs";

    treefmt-nix.url = "github:numtide/treefmt-nix";
    treefmt-nix.inputs.nixpkgs.follows = "nixpkgs";

    llm-agents.url = "github:numtide/llm-agents.nix";
    llm-agents.inputs.nixpkgs.follows = "nixpkgs";

    # NousResearch/hermes-agent#152542 (patchelf 0.15.2 build fix); back to upstream once merged
    hermes-agent.url = "github:lassulus/hermes-agent/fix/nix-patchelf-version";
    hermes-agent.inputs.nixpkgs.follows = "nixpkgs";

    agentd.url = "github:lassulus/agentd/web-ui";
    agentd.inputs.nixpkgs.follows = "nixpkgs";

    # Minecraft server for mc.lassul.us (configs/services/mc.nix)
    mc-lassul-us.url = "github:lassulus/mc.lassul.us";
    mc-lassul-us.inputs.nixpkgs.follows = "nixpkgs";

    nixpkgs-triage.url = "github:Lassulus/nixpkgs-triage";
    nixpkgs-triage.inputs.nixpkgs.follows = "nixpkgs";

    wrappers.url = "github:lassulus/wrappers";
    # wrappers.url = "git+file:/home/lass/src/wrappers";
    wrappers.inputs.nixpkgs.follows = "nixpkgs";

    # S3-backed binary cache cache.lassul.us (configs/nix-cache.nix), the
    # build farm and CI push their builds there. Fork for
    # `push --ignore-upstream-key` (not upstream yet). It rebases onto
    # Mic92/niks3 daily (its .github/workflows/rebase-upstream.yml), so
    # `nix flake update niks3` follows upstream.
    niks3.url = "github:lassulus/niks3";
    niks3.inputs.nixpkgs.follows = "nixpkgs";
    niks3.inputs.treefmt-nix.follows = "treefmt-nix";

    # Build farm (configs/nix-farm): nix-grpc-daemon, its envoy balancer and
    # the grpc:// store plugin. Not in nixpkgs. Its NixOS modules build the
    # packages from the source tree they come with (nix/packages), so the
    # source has to be there at evaluation time, without import from
    # derivation (CI evaluates without IFD).
    nix-grpc-store.url = "github:Mic92/nix-grpc-store";
    nix-grpc-store.inputs.nixpkgs.follows = "nixpkgs";
    nix-grpc-store.inputs.niks3.follows = "niks3";

    byoidc.url = "github:lassulus/byoidc";
    byoidc.inputs.nixpkgs.follows = "nixpkgs";
    byoidc.inputs.treefmt-nix.follows = "treefmt-nix";

    # Nix on Android, the phone massulus (machines/massulus/droid-nix.nix)
    droid-nix.url = "github:lassulus/droid-nix";
    droid-nix.inputs.nixpkgs.follows = "nixpkgs";

    # NixOS vars (nixos-secrets, nixpkgs PR 547171): the secrets module and
    # CLI, see modules/secrets
    nixos-secrets.url = "github:lassulus/nixos-secrets-flake";
    nixos-secrets.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs =
    inputs@{
      self,
      nixpkgs,
      clan-core,
      ...
    }:
    let
      clan = clan-core.lib.clan {
        self = self;
        # clan-core makes every directory under machines/ an inventory machine
        # (modules/clan/module.nix), with no option to exclude one. The
        # droid-nix devices massulus and snowball (droidNixConfigurations
        # below) are not clan machines, so clan reads the flake without their
        # directories.
        directory = toString (
          nixpkgs.lib.fileset.toSource {
            root = ./.;
            fileset = nixpkgs.lib.fileset.difference ./. (
              nixpkgs.lib.fileset.unions [
                ./machines/massulus
                ./machines/snowball
              ]
            );
          }
        );
        specialArgs.self = self;
        # the flake's nixpkgs instance (nixpkgs.nix) also for clan's
        # per-system evaluations of the machines (vars generation)
        pkgsForSystem = system: self.pkgs.${system} or null;
        modules = import ./clan_modules { inherit nixpkgs; };
        vars.settings.secretStore = "password-store";
        meta.domain = "s";
        inventory = {
          meta.name = "superconfig";
          machines = {
            ignavia.tags = [
              "laptop"
              "focus"
            ];
            aergia.tags = [
              "laptop"
              "focus"
            ];
            barnacle = {
              machineClass = "darwin";
              tags = [
                "laptop"
                "focus"
              ];
            };
            icarus.tags = [ "laptop" ];
            neoprism.tags = [ "server" ];
            starkstrom = {
              tags = [ "server" ];
              deploy.forwardAgent = true;
            };
            acheron.tags = [ "server" ];
          };
          instances = {
            tor = {
              roles.server.tags.all = { };
            };
            retiolum = {
              module.input = "self";
              roles.default.tags.nixos = { };
            };
            internet = {
              roles.default.machines = {
                neoprism.settings.host = "neoprism.lassul.us";
                neoprism.settings.port = 45621;
                starkstrom.settings.host = "194.110.87.67";
                starkstrom.settings.port = 45621;
              };
            };
            state-version = {
              module.name = "importer";
              roles.default.tags.all = { };
              roles.default.settings.extraModules = [
                {
                  clan.core.state-version.enable = true;
                }
              ];
            };
            yggdrasil = {
              roles.default.tags.nixos = { };
              roles.default.extraModules = [
                (
                  { config, lib, ... }:
                  let
                    inherit (config.services.yggdrasil) settings;
                    # "tcp://[::]:6443" -> "6443"
                    urlPort = url: lib.last (lib.splitString ":" url);
                  in
                  {
                    lass.ports =
                      lib.genAttrs (map urlPort settings.Listen) (port: "yggdrasil-${port}")
                      // lib.genAttrs (lib.unique (map (i: toString i.Port) settings.MulticastInterfaces)) (
                        _: "yggdrasil-multicast"
                      )
                      # multicast beacons, fixed in yggdrasil itself
                      // {
                        "9001" = "yggdrasil-beacon";
                      };
                  }
                )
              ];
            };
            tor-yggdrasil = {
              module.name = "tor";
              roles.client.tags.nixos = { };
              roles.client.extraModules = [
                (
                  { config, ... }:
                  {
                    lass.ports.${toString config.services.tor.client.socksListenAddress.port} = "tor-socks";
                  }
                )
              ];
              roles.server.tags.nixos = { };
              roles.server.settings = {
                secretHostname = false;
                portMapping = [
                  {
                    # tcp
                    port = 6443;
                    target.port = 6443;
                  }
                  {
                    # tls
                    port = 6446;
                    target.port = 6443;
                  }
                ];
              };
            };
          };
        };
        machines =
          nixpkgs.lib.mapAttrs
            (machineName: _: {
              imports = [
                ./machines/${machineName}/physical.nix
                ./modules/secrets
              ];
            })
            (
              nixpkgs.lib.filterAttrs (
                machineName: _: builtins.pathExists ./machines/${machineName}/physical.nix
              ) (builtins.readDir ./machines)
            );
      };
    in
    clan-core.inputs.flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
        "x86_64-darwin"
      ];
      imports = [
        ./formatter.nix
        ./nixpkgs.nix
        ./overlays/flake-module.nix
        ./pkgs/flake-module.nix
        ./keys/flake-module.nix
        ./skills/flake-module.nix

        ./wrapperModules/pi/flake-module.nix
        ./wrapperModules/noctalia/flake-module.nix
        {
          options.flake.wrapperModules = nixpkgs.lib.mkOption {
            type = nixpkgs.lib.types.lazyAttrsOf nixpkgs.lib.types.raw;
            default = { };
          };
        }
      ]
      ++ (
        # Auto-import all flake-module.nix files from tools subdirectories
        let
          toolDirs = builtins.attrNames (
            nixpkgs.lib.filterAttrs (_: type: type == "directory") (builtins.readDir ./tools)
          );
        in
        map (dir: ./tools + "/${dir}/flake-module.nix") toolDirs
      );
      flake.nixosConfigurations = clan.config.nixosConfigurations;
      # The machine toplevels as plain derivations, for CI's machine jobs
      # (.github/workflows/ci.yml) and tools/cve-scan.
      flake.ciToplevels = nixpkgs.lib.mapAttrs (
        _: c: c.config.system.build.toplevel
      ) clan.config.nixosConfigurations;
      # The phone, CI builds it on aarch64 (.github/workflows/ci.yml). Its
      # overlay only trims the phone's closure (*-phone packages), so it
      # stays machine-local, on top of the flake's nixpkgs instance.
      flake.droidNixConfigurations.massulus = inputs.droid-nix.lib.droidNixConfiguration {
        pkgs = self.pkgs.aarch64-linux.appendOverlays [ (import ./machines/massulus/overlay.nix) ];
        modules = [ ./machines/massulus/droid-nix.nix ];
        extraSpecialArgs.self = self;
      };
      # The car's CarPlay AI box, also droid-nix on aarch64.
      flake.droidNixConfigurations.snowball = inputs.droid-nix.lib.droidNixConfiguration {
        pkgs = self.pkgs.aarch64-linux;
        modules = [ ./machines/snowball/droid-nix.nix ];
        extraSpecialArgs.self = self;
      };
      flake.clanInternals = clan.config.clanInternals;
      flake.darwinConfigurations = clan.config.darwinConfigurations;
      flake.clan = clan.config;
      # clan-core imports data-mesher's module unconditionally; we don't run
      # data-mesher or dm-dns, so an empty module stands in for it.
      flake.nixosModules.data-mesher = { };

      perSystem =
        {
          lib,
          pkgs,
          system,
          ...
        }:
        {
          # drop the override once clan-core stops pinning nixVersions.nix_2_31
          # (removed from nixpkgs), the overridePythonAttrs once it splits its
          # makeWrapperArgs
          packages.clan-cli =
            (clan-core.packages.${system}.clan-cli.override {
              nix = pkgs.nixVersions.nix_2_34;
            }).overridePythonAttrs
              (o: {
                makeWrapperArgs = lib.concatMap (
                  a: if lib.hasPrefix "--unset " a then lib.splitString " " a else [ a ]
                ) o.makeWrapperArgs;
              });
          # CI pushes the builds of its GitHub runners to cache.lassul.us with
          # it (.github/niks3-push.sh)
          packages.niks3 = inputs.niks3.packages.${system}.niks3;
          # CI builds the machines on the build farm with it
          # (.github/farm-build.sh)
          packages.nix-with-grpc = inputs.nix-grpc-store.lib.wrapNix pkgs pkgs.nixVersions.latest;
          # The input only has Linux packages: built from its package.nix,
          # without bubblewrap on darwin (deploy runs --no-sandbox there).
          packages.nixos-secrets =
            (pkgs.callPackage "${inputs.nixos-secrets}/pkgs/by-name/ni/nixos-secrets/package.nix" {
              bubblewrap = if pkgs.stdenv.hostPlatform.isLinux then pkgs.bubblewrap else null;
            }).overrideAttrs
              {
                # Upstream's sandbox has a writable overlay as / (cwd writes
                # land there) and /dev/{null,random,urandom}; it also gets
                # /proc (nix key generate reads /proc/self/exe) and HOME
                # (syncthing needs one). Its fake /etc/passwd only has root, so
                # ssh-keygen run by a normal user found no user for its uid: the
                # caller gets a line too ("user" if the host has no entry for
                # its uid). Strict mode and PATH are the
                # generators' own (writeShellApplication). A dry run gives a
                # secret it would generate a new id, as a real run does, so its
                # dependents are listed as regenerated instead of the run
                # failing with a KeyError on them.
                postPatch = ''
                  substituteInPlace nixos_secrets/generate.py \
                    --replace-fail '"--clearenv",' '"--proc", "/proc", "--clearenv", "--setenv", "HOME", "/tmp",' \
                    --replace-fail "print(f\"Generating '{entry}'\")" \
                      "print(f\"Generating '{entry}'\"); args.dry_run and up_to_date_meta.update({entry: SecretsMetadata.fresh({})})" \
                    --replace-fail 'f.write("root:x:0:0:System Administrator:/var/empty:/run/current-system/sw/bin/nologin")' \
                      'f.write("root:x:0:0:System Administrator:/var/empty:/run/current-system/sw/bin/nologin\n"); os.getuid() and f.write("%s:x:%d:%d::/var/empty:/run/current-system/sw/bin/nologin\n" % (next((p.pw_name for p in __import__("pwd").getpwall() if p.pw_uid == os.getuid()), "user"), os.getuid(), os.getgid()))'
                '';
              };
          devShells.default = pkgs.mkShellNoCC {
            packages = [
              self.packages.${pkgs.system}.pass
              self.packages.${pkgs.system}.secrets-prompts
              (self.legacyPackages.${system}.bin_shim {
                name = "clan";
                pkg_name = "clan-cli";
              })
            ];
          };
          # orca: see pkgs/orca (darwin launcher fix).
          legacyPackages.llm =
            inputs.llm-agents.packages.${system}
            // lib.optionalAttrs (self.packages.${system} ? orca) { inherit (self.packages.${system}) orca; };
          # Check Darwin configurations can be evaluated (without building).
          # CI builds the NixOS machines (ciToplevels) and barnacle
          # (.github/workflows/ci.yml).
          checks =
            lib.mapAttrs' (
              name: config:
              lib.nameValuePair "darwin-${name}" (
                pkgs.runCommand "eval-darwin-${name}" { } ''
                  # Force evaluation of the system path without building
                  echo "Evaluating ${name}: ${builtins.unsafeDiscardStringContext config.system.drvPath}"
                  touch $out
                ''
              )
            ) (lib.filterAttrs (_: config: config.pkgs.system == system) self.darwinConfigurations)
            # NixOS tests of shared configs
            // lib.optionalAttrs pkgs.stdenv.hostPlatform.isx86_64 {
              nginx = import ./configs/nginx-test.nix { inherit pkgs; };
              stalwart = import ./configs/stalwart/test.nix {
                inherit pkgs;
                inherit (self.packages.${system}) stalwart bulwark;
              };
              helios = import ./configs/services/helios/test.nix {
                inherit pkgs;
                inherit (self.packages.${system}) helios-server;
              };
              nix-farm = import ./configs/nix-farm/test.nix { inherit pkgs self; };
              initrd-unlock = import ./configs/initrd-unlock/test.nix { inherit pkgs; };
              # configs/services/git/ci-trigger.py against a fake knot
              tangled-ci-trigger = pkgs.runCommand "tangled-ci-trigger-test" { } ''
                ${lib.getExe pkgs.python3} ${./configs/services/git/ci-trigger-test.py} \
                  ${./configs/services/git/ci-trigger.py}
                touch $out
              '';
              # VM test of modules/secrets
              secrets-pass = import ./modules/secrets/test.nix { inherit self pkgs; };
            };
        };
      flake.lib = import ./lib { inherit (nixpkgs) lib; };
    };
}
