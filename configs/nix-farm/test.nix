# NixOS test of the build farm (common.nix) with its real modules:
# neoprism runs scheduler.nix next to a niks3 on a local S3 (upstream's test
# node), atlas and styx run builder.nix (styx with no-vm-tests.nix, atlas
# with pause.nix on, as the machines do), coaxmetal runs client.nix. The nodes
# talk over an interface named retiolum with their kartei addresses, so the
# modules' firewall rules and addresses apply as they are. What the test
# replaces: secrets.store (its generators run at build time), the ACME
# certificate of farm.lassul.us and the public certificates of
# niks3.lassul.us and cache.lassul.us (a CA the nodes trust like Let's
# Encrypt), and GitHub's OIDC issuer (niks3's mock).
{ pkgs, self }:
let
  inherit (pkgs) lib;
  common = import ./common.nix;
  niks3 = self.inputs.niks3;
  ip = name: self.inputs.kartei.hosts.${name}.nets.retiolum.ip4.addr;
  neoprism = ip "neoprism";
  apiToken = "farm-token-that-is-at-least-36-characters-long";
  issuer = "http://${neoprism}:8080/oidc";

  public = pkgs.runCommand "nix-farm-test-public-certs" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out && cd $out
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
      -keyout ca.key -out ca.crt -days 3650 -subj /CN=public-ca
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
      -keyout server.key -out server.csr -subj /CN=lassul.us
    printf '%s\n' \
      "subjectAltName=DNS:${common.domain},DNS:niks3.lassul.us,DNS:cache.lassul.us" \
      "extendedKeyUsage=serverAuth" > server.ext
    openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -set_serial 1 \
      -days 3650 -extfile server.ext -out server.crt
  '';

  # secrets.store without its backends: every generator runs at build time
  # in a derivation, and a file's path is its file in there. The shared CA
  # comes out the same on every node, its generator is the same derivation.
  vars =
    { config, ... }:
    let
      store = config.secrets.store;
    in
    {
      options.clan.core.settings.machine.name = lib.mkOption {
        type = lib.types.str;
        default = config.networking.hostName;
      };
      options.secrets.store = lib.mkOption {
        default = { };
        type = lib.types.attrsOf (
          lib.types.submodule (
            { name, config, ... }:
            let
              secret = config;
            in
            {
              freeformType = lib.types.attrsOf lib.types.anything;
              options = {
                dependencies = lib.mkOption {
                  type = lib.types.listOf lib.types.str;
                  default = [ ];
                };
                generate = lib.mkOption { type = lib.types.functionTo lib.types.str; };
                generated = lib.mkOption {
                  type = lib.types.package;
                  readOnly = true;
                  default = pkgs.runCommand "secrets-${name}" { } ''
                    mkdir -p $out in
                    ${lib.concatMapStrings (dep: "ln -s ${store.${dep}.generated} in/${dep}\n") secret.dependencies}
                    export in=$PWD/in
                    ${secret.generate { inherit pkgs; }}
                  '';
                };
                files = lib.mkOption {
                  default = { };
                  type = lib.types.attrsOf (
                    lib.types.submodule (
                      { name, ... }:
                      {
                        freeformType = lib.types.attrsOf lib.types.anything;
                        options.path = lib.mkOption {
                          type = lib.types.str;
                          default = "${secret.generated}/${name}";
                        };
                      }
                    )
                  );
                };
              };
            }
          )
        );
      };
      # modules/secrets' installer, which activation scripts reading
      # secrets come after
      config.system.activationScripts.setupSecrets = "";
    };

  node =
    { config, ... }:
    {
      imports = [
        vars
        ../../modules/ports.nix
      ];
      virtualisation.vlans = lib.mkForce [ ];
      virtualisation.interfaces.retiolum = {
        vlan = 1;
        assignIP = false;
      };
      networking.interfaces.retiolum.ipv4.addresses = [
        {
          address = ip config.networking.hostName;
          prefixLength = 16;
        }
      ];
      networking.hosts.${neoprism} = [
        common.domain
        "niks3.lassul.us"
        "cache.lassul.us"
        # S3, niks3 hands the builders upload URLs there
        "neoprism"
      ];
      security.pki.certificateFiles = [ "${public}/ca.crt" ];
      nix.package = pkgs.nixVersions.latest;
      nix.settings.experimental-features = [ "nix-command" ];
      # nothing but the farm's cache is reachable
      nix.settings.substituters = lib.mkForce [ common.cacheUrl ];
      environment.systemPackages = [ pkgs.curl ];
      virtualisation.memorySize = 2048;
      virtualisation.cores = 2;
    };

  # the farm nodes: the mock issuer, the signing key of upstream's niks3
  # test node
  farmNode = {
    services.nix-grpc-daemon.oidc = {
      allow_insecure = true;
      providers.github.issuer = lib.mkForce issuer;
    };
    services.nix-grpc-daemon.niks3.publicKeys = lib.mkForce [
      "farm-test-1:RkClDwvfixdOwourBI4UD9hudE3xfU5EBQcMFUVuRV8="
    ];
  };

  builder = {
    imports = [
      node
      farmNode
      ./builder.nix
      ./client.nix
    ];
    # a test VM's /nix is small
    services.nix-grpc-daemon.minFree = "100M";
  };

  # A build's view of its own priority, from /proc/self/stat: nice (field
  # 19) and scheduling policy (field 41, 5 = SCHED_IDLE). `features`: its
  # requiredSystemFeatures.
  probe = pkgs.writeText "probe.nix" ''
    { tag, features ? [ ] }:
    derivation {
      name = "farm-probe-''${tag}";
      system = "x86_64-linux";
      builder = "/bin/sh";
      requiredSystemFeatures = features;
      args = [ "-c" "read -r stat < /proc/self/stat; set -- $stat; echo ''${tag} nice=\''${19} policy=\''${41} > $out" ];
    }
  '';
  # A build that spins for a minute (no sleep in the sandbox's sh), marked
  # for pgrep
  long = pkgs.writeText "long.nix" ''
    derivation {
      name = "farm-long";
      system = "x86_64-linux";
      builder = "/bin/sh";
      requiredSystemFeatures = [ "nixos-test" ];
      args = [ "-c" ": farm-long-marker; read -r s _ < /proc/uptime; while read -r u _ < /proc/uptime; [ \''${u%.*} -lt $(( \''${s%.*} + 60 )) ]; do :; done; echo done > $out" ];
    }
  '';
  # /tmp/token: a token of the mock issuer as GitHub issues it to ci.yml of
  # the repository $1
  token = pkgs.writeShellScript "token" ''
    ${lib.getExe pkgs.curl} -sfG http://${neoprism}:8081/issue \
      --data-urlencode aud=https://${common.domain} \
      --data-urlencode "sub=repo:$1:ref:refs/heads/master" \
      --data-urlencode "repository=$1" \
      --data-urlencode "claims={\"job_workflow_ref\":\"$1/.github/workflows/ci.yml@refs/heads/master\"}" \
      -o /tmp/token
  '';
  store = "grpc://${common.domain}:${toString common.port}?token-file=/tmp/token";
in
pkgs.testers.runNixOSTest {
  name = "nix-farm";
  globalTimeout = 1800;
  node.specialArgs.self = self;

  nodes = {
    neoprism =
      { config, ... }:
      {
        imports = [
          node
          farmNode
          ./scheduler.nix
          (import "${self.inputs.nix-grpc-store}/tests/lib/niks3-node.nix" {
            inherit pkgs niks3 apiToken;
            listenHost = "neoprism";
          })
        ];
        virtualisation.memorySize = lib.mkForce 3072;
        secrets.store.niks3 = {
          files."api-token" = { };
          generate =
            { pkgs, ... }: "${pkgs.writeShellScript "niks3" "printf %s ${apiToken} > $out/api-token"}";
        };
        services.niks3.nginx = {
          enable = true;
          domain = "niks3.lassul.us";
          enableACME = false;
        };
        services.nginx.virtualHosts = {
          "niks3.lassul.us" = {
            sslCertificate = "${public}/server.crt";
            sslCertificateKey = "${public}/server.key";
          };
          # configs/nix-cache.nix serves the cache from B2, here niks3's read
          # proxy does
          "cache.lassul.us" = {
            forceSSL = true;
            sslCertificate = "${public}/server.crt";
            sslCertificateKey = "${public}/server.key";
            locations."/".proxyPass = "http://127.0.0.1:5751";
          };
        };
        security.acme = {
          acceptTerms = true;
          defaults.email = "acme@example.org";
        };
        systemd.services.envoy.serviceConfig.LoadCredential = lib.mkForce [
          "fullchain.pem:${public}/server.crt"
          "key.pem:${public}/server.key"
          "ca.crt:${config.secrets.store.nix-farm-node.files."ca.crt".path}"
          "lb.crt:${config.secrets.store.nix-farm-lb.files."lb.crt".path}"
          "lb.key:${config.secrets.store.nix-farm-lb.files."lb.key".path}"
        ];
        systemd.services.mock-oidc = {
          wantedBy = [ "multi-user.target" ];
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
          serviceConfig.Restart = "on-failure";
          serviceConfig.ExecStart = "${
            lib.getExe niks3.packages.${pkgs.stdenv.hostPlatform.system}.mock-oidc-server
          } -addr ${neoprism}:8080 -issue-addr 0.0.0.0:8081";
        };
        networking.firewall.interfaces.retiolum.allowedTCPPorts = [
          443
          8080
          8081
        ];
      };
    atlas = {
      imports = [ builder ];
      # configs/sunray.nix, without Sunshine
      options.lass.sunshine.user = lib.mkOption { default = "games"; };
      config = {
        lass.nix-farm.pauseWhileStreaming = true;
        users.users.games.isNormalUser = true;
      };
    };
    styx = {
      imports = [
        builder
        ./no-vm-tests.nix
      ];
    };
    coaxmetal = {
      imports = [
        node
        ./client.nix
      ];
    };
  };

  testScript =
    { nodes, ... }:
    ''
      import re

      builders = {"${ip "atlas"}": atlas, "${ip "styx"}": styx}
      port = "${toString common.nodePort}"

      start_all()
      neoprism.wait_for_unit("niks3.service")
      neoprism.wait_for_unit("nginx.service")
      neoprism.wait_for_unit("mock-oidc.service")
      neoprism.wait_for_unit("nix-grpc-daemon.service")
      neoprism.wait_for_unit("envoy.service")

      def wait_healthy(addrs):
          for a in addrs:
              neoprism.wait_until_succeeds(
                  f"curl -sf localhost:9901/clusters | grep -F 'x86_64-linux::{a}:{port}::health_flags::healthy'",
                  timeout=180,
              )

      def build(tag, features="[]"):
          """Builds the probe on coaxmetal through the build hook, returns its output path and content."""
          out = coaxmetal.succeed(
              f"nix-build --max-jobs 0 --no-out-link ${probe} --argstr tag {tag} --arg features '{features}'"
          ).strip()
          return out, coaxmetal.succeed(f"cat {out}").strip()

      def builder_of(out):
          """The builder the scheduler assigned the probe's derivation to."""
          drv = coaxmetal.succeed(f"nix-store -q --deriver {out}").strip().removeprefix("/nix/store/")
          line = neoprism.succeed(f"journalctl -u nix-grpc-daemon -o cat | grep -F 'event=assigned drv={drv} '")
          m = re.search(r"addr=([0-9.]+):", line)
          assert m, line
          return m.group(1)

      with subtest("the builders register with the scheduler over retiolum"):
          wait_healthy(builders)

      with subtest("remote builder: client certificate, built at the lowest priority, published to the cache"):
          out, content = build("hook")
          assert content == "hook nice=19 policy=5", content
          assert builder_of(out) in builders
          neoprism.fail(f"nix-store --check-validity {out}")
          h = out.removeprefix("/nix/store/")[:32]
          neoprism.wait_until_succeeds(f"curl -sf https://cache.lassul.us/{h}.narinfo", timeout=60)

      with subtest("the farm daemon and nix-daemon on the builders run at the lowest priority"):
          for b in [atlas, styx]:
              for unit in ["nix-grpc-daemon", "nix-daemon"]:
                  b.succeed(f"systemctl start {unit}")
                  pid = b.succeed(f"systemctl show -P MainPID {unit}").strip()
                  # nice, which ps shows as "-" for SCHED_IDLE
                  b.succeed(f"test $(cut -d' ' -f19 /proc/{pid}/stat) = 19")
                  b.succeed(f"chrt -p {pid} | grep -q SCHED_IDLE")
                  b.succeed(f"ionice -p {pid} | grep -qx idle")

      with subtest("CI: nix build --store with a GitHub OIDC token of the repository"):
          coaxmetal.succeed("${token} lassulus/superconfig")
          out = coaxmetal.succeed(
              "nix build --store '${store}' --eval-store auto --print-out-paths -f ${probe} --argstr tag oidc"
          ).strip()
          h = out.removeprefix("/nix/store/")[:32]
          neoprism.wait_until_succeeds(f"curl -sf https://cache.lassul.us/{h}.narinfo", timeout=60)

      with subtest("a token of another repository gets nothing"):
          coaxmetal.succeed("${token} mallory/superconfig")
          coaxmetal.fail(
              "timeout 200 nix build --store '${store}' --eval-store auto -f ${probe} --argstr tag mallory"
          )

      with subtest("a stopped builder gets no builds"):
          atlas.systemctl("stop nix-grpc-daemon")
          neoprism.wait_until_fails(
              "curl -sf localhost:9901/clusters | grep -F 'x86_64-linux::${ip "atlas"}:'", timeout=120
          )
          out, content = build("styx-only")
          assert builder_of(out) == "${ip "styx"}"

      # A VM test needs kvm and nixos-test; the probes need nixos-test only,
      # kvm would bind /dev/kvm into the sandbox, which the test VMs lack.
      with subtest("a VM test does not go to a builder without nixos-test"):
          # styx (no-vm-tests.nix) is connected, atlas is stopped
          coaxmetal.succeed("${token} lassulus/superconfig")
          err = coaxmetal.fail(
              "timeout 300 nix build --store '${store}' --eval-store auto -f ${probe}"
              " --argstr tag vm-test-unplaceable --arg features '[\"nixos-test\"]' 2>&1"
          )
          assert "offers features" in err, err
          atlas.systemctl("start nix-grpc-daemon")
          wait_healthy(builders)

      with subtest("VM tests go to the builders with nixos-test"):
          for i in range(3):
              out, content = build(f"vm-test-{i}", '["nixos-test"]')
              assert builder_of(out) == "${ip "atlas"}", content

      with subtest("streaming pauses the builders at once, a deploy does not resume them"):
          import json
          prep = json.loads(${builtins.toJSON nodes.atlas.services.sunshine.settings.global_prep_cmd})[0]
          # the build runs on atlas, the only builder with nixos-test
          coaxmetal.succeed(
              "systemd-run --unit long-build -E PATH=$PATH sh -c"
              " 'nix-build --max-jobs 0 --no-out-link ${long}; echo $? > /tmp/long.rc'"
          )
          atlas.wait_until_succeeds("pgrep -f 'farm-long-[m]arker'", timeout=120)
          # Sunshine's do command, as the Sunshine user
          atlas.succeed(f"su games -c '{prep['do']}'")
          atlas.wait_until_fails("pgrep -f 'farm-long-[m]arker'", timeout=10)
          atlas.fail("systemctl is-active nix-grpc-daemon")
          # what a deploy (switch-to-configuration) starts
          atlas.succeed("systemctl start multi-user.target nix-grpc-daemon")
          atlas.fail("systemctl is-active nix-grpc-daemon")
          # the Sunshine user may only pause
          atlas.fail("su games -c 'systemctl start nix-grpc-daemon'")
          atlas.succeed(f"su games -c '{prep['undo']}'")
          atlas.wait_for_unit("nix-grpc-daemon.service")
          wait_healthy(builders)
          # the farm builds it again on atlas
          coaxmetal.wait_until_succeeds("test -e /tmp/long.rc", timeout=180)
          coaxmetal.succeed("test $(cat /tmp/long.rc) = 0")

      with subtest("builds go on after a scheduler restart"):
          neoprism.systemctl("restart nix-grpc-daemon")
          out, content = build("after-restart")
          assert content == "after-restart nice=19 policy=5", content
    '';
}
