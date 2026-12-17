# configs/go.nix behind nginx as on neoprism. What go-links does with a
# request is tested in main_test.go; here: the request reaches it unchanged
# through nginx, by both names and only from retiolum, and the links
# outlive a restart.
{ self, pkgs }:
pkgs.testers.runNixOSTest {
  name = "go-links";
  node.specialArgs = { inherit self; };
  nodes.machine =
    { lib, ... }:
    {
      imports = [
        ../../modules/ports.nix
        ../../configs/nginx.nix
        ../../configs/go.nix
      ];
      # stands in for retiolum
      config.networking.interfaces.lo.ipv4.addresses = [
        {
          address = "10.243.0.1";
          prefixLength = 32;
        }
      ];
      # modules/backup.nix needs modules/secrets; only the state is used here
      options.lass.backup.state = lib.mkOption { type = lib.types.attrsOf lib.types.anything; };
    };

  testScript =
    { nodes, ... }:
    let
      port = toString nodes.machine.lass.servicePorts.go-links;
    in
    ''
      machine.wait_for_unit("nginx.service")
      machine.wait_for_unit("go-links.service")
      machine.wait_for_open_port(80)
      machine.wait_for_open_port(${port})

      CURL = "curl -s --resolve go.r:80:10.243.0.1 --resolve go:80:10.243.0.1"

      def go(path, host="go.r"):
          return machine.succeed(
              f"{CURL} -o /dev/null -w '%{{http_code}} %{{redirect_url}}' 'http://{host}{path}'"
          ).strip()

      def expect(got, want):
          assert got == want, f"{got!r} != {want!r}"

      with subtest("fixed link, path and query passed on still encoded"):
          expect(go("/wiki/a%20b?x=1"), "302 http://wiki.r/a%20b?x=1")
          expect(go("/wiki", host="go"), "302 http://wiki.r/")
          expect(go("/nope"), "404")

      with subtest("only from retiolum: the name alone is not enough"):
          for host in ["go.r", "go"]:
              out = machine.succeed(
                  f"curl -s -o /dev/null -w '%{{http_code}}' --resolve {host}:80:127.0.0.1 -d url=http://evil.example http://{host}/evil"
              )
              expect(out, "403")
          expect(go("/evil"), "404")

      with subtest("create a link, named after the host asked"):
          out = machine.succeed(f"{CURL} -d url=https://nixos.org/manual http://go.r/nix")
          expect(out, "http://go.r/nix\n")
          expect(go("/nix/x"), "302 https://nixos.org/manual/x")

      with subtest("page lists it"):
          page = machine.succeed(f"{CURL} -f 'http://go.r/?q=nixos'")
          assert '<a href="/nix">nix</a>' in page, page
          assert '<a href="/wiki">' not in page, page

      with subtest("links outlive a restart"):
          machine.succeed("systemctl restart go-links.service")
          machine.wait_for_open_port(${port})
          expect(go("/nix"), "302 https://nixos.org/manual")
    '';
}
