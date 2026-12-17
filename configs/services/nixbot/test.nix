# ./default.nix next to ../gitea behind configs/nginx.nix, with a
# self-signed certificate for git.lassul.us and ci.lassul.us: nixbot-gitea
# makes the bot user, its token and the OAuth2 app (again after losing one,
# else not); a repository tagged with the topic and shared with nixbot is
# enabled on the first discovery, gets the webhook, and a push is evaluated,
# built and reported as commit statuses; an untagged one is left alone. The
# build farm is not here: the test switches buildStore off, so the check is
# built in the VM's own store.
{ pkgs, self }:
let
  certs = pkgs.runCommand "nixbot-test-certs" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=git.lassul.us \
      -addext "subjectAltName=DNS:git.lassul.us,DNS:ci.lassul.us" \
      -keyout $out/key.pem -out $out/cert.pem
  '';
  tls = {
    sslCertificate = "${certs}/cert.pem";
    sslCertificateKey = "${certs}/key.pem";
    enableACME = pkgs.lib.mkForce false;
  };
  flake = pkgs.writeText "flake.nix" ''
    {
      outputs = { self }: {
        checks.x86_64-linux.hello = derivation {
          name = "hello";
          system = "x86_64-linux";
          builder = "/bin/sh";
          args = [ "-c" "echo hello > $out" ];
        };
      };
    }
  '';
in
pkgs.testers.runNixOSTest {
  name = "nixbot";
  node.specialArgs.self = self;
  nodes.machine =
    { lib, ... }:
    {
      imports = [
        ../../../modules/ports.nix
        ../../../modules/zitadel
        ../../nginx.nix
        ../gitea
        ./default.nix
      ];
      # modules/backup.nix needs modules/secrets; only the state is used here
      options.lass.backup.state = lib.mkOption { type = lib.types.attrsOf lib.types.anything; };
      # niks3's API token (./default.nix), unused without the push
      options.secrets.store = lib.mkOption { type = lib.types.attrsOf lib.types.anything; };
      config = {
        networking.hosts."127.0.0.1" = [
          "git.lassul.us"
          "ci.lassul.us"
        ];
        security.pki.certificateFiles = [ "${certs}/cert.pem" ];
        services.nginx.virtualHosts."git.lassul.us" = tls;
        services.nginx.virtualHosts."ci.lassul.us" = tls;
        # nixbot's Python takes its CAs from here, else from nixpkgs' bundle
        systemd.services.nixbot.environment.NIX_SSL_CERT_FILE = "/etc/ssl/certs/ca-certificates.crt";
        # ci.lassul.us is a public address on neoprism, loopback here
        services.gitea.settings.security.ALLOWED_HOST_LIST = "loopback";

        # no eve: build in the local store, no push to cache.lassul.us
        services.nixbot.buildStore.url = lib.mkForce null;
        services.nixbot.postBuildSteps = lib.mkForce [ ];
        secrets.store.niks3.files."api-token".path = "/dev/null";
        programs.nix-grpc-store.enable = lib.mkForce false;

        nix.settings = {
          experimental-features = [
            "nix-command"
            "flakes"
          ];
          substituters = lib.mkForce [ ];
        };
        environment.systemPackages = [
          pkgs.git
          pkgs.jq
        ];
        virtualisation = {
          memorySize = 4096;
          diskSize = 4096;
          cores = 2;
        };
      };
    };

  testScript =
    { nodes, ... }:
    let
      gitea = nodes.machine.services.gitea.package;
      backup = nodes.machine.lass.backup.state.nixbot;
      preBackup = pkgs.writeShellScript "pre-backup" backup.preBackup;
    in
    ''
      import json

      def cli(args):
          return machine.succeed(
              "runuser -u gitea -- env GITEA_WORK_DIR=/var/lib/gitea GITEA_CUSTOM=/var/lib/gitea/custom "
              f"HOME=/var/lib/gitea ${gitea}/bin/gitea {args}"
          )

      def psql(query):
          return machine.succeed(f"runuser -u gitea -- psql -tA gitea <<'EOF'\n{query}\nEOF").strip()

      def secret(name):
          return machine.succeed(f"cat /var/lib/nixbot-gitea/{name}").strip()

      def bot_login():
          return machine.succeed(
              f"curl -fsS -H 'Authorization: token {secret('token')}' https://git.lassul.us/api/v1/user | jq -r .login"
          ).strip()

      def token_error(client_secret):
          return json.loads(machine.succeed(
              "curl -sS https://git.lassul.us/login/oauth/access_token "
              f"-d grant_type=authorization_code -d code=x -d client_id=nixbot -d client_secret={client_secret} "
              "-d redirect_uri=https://ci.lassul.us/auth/gitea/callback"
          ))["error_description"]

      start_all()
      machine.wait_for_unit("gitea.service")
      machine.wait_for_unit("nixbot-gitea.service")
      machine.wait_for_unit("nixbot.service")
      machine.wait_until_succeeds("curl -fsS https://ci.lassul.us/health", timeout=120)

      with subtest("nixbot-gitea: bot user, token, OAuth2 app with the pinned client id"):
          assert bot_login() == "nixbot"
          scope = psql("select scope from access_token where name = 'nixbot'")
          assert sorted(scope.split(",")) == ["read:user", "write:issue", "write:repository"], scope
          app = psql("select confidential_client, redirect_uris from oauth2_application where client_id = 'nixbot'")
          assert app == 't|["https://ci.lassul.us/auth/gitea/callback"]', app
          out = token_error(secret("oauth-secret"))
          assert out == "client is not authorized", out
          out = token_error("wrong")
          assert out == "invalid client secret", out

      with subtest("nixbot-gitea: nothing new on a restart, a lost token is replaced"):
          token, oauth = secret("token"), secret("oauth-secret")
          machine.systemctl("restart nixbot-gitea")
          assert (secret("token"), secret("oauth-secret")) == (token, oauth)
          machine.succeed("rm /var/lib/nixbot-gitea/token")
          machine.systemctl("restart nixbot-gitea")
          assert secret("token") != token
          assert bot_login() == "nixbot"
          assert psql("select count(*) from access_token where name = 'nixbot'") == "1"
          assert secret("oauth-secret") == oauth

      with subtest("login through Gitea, no control without it"):
          out = machine.succeed("curl -sS -o /dev/null -w '%{redirect_url}' https://ci.lassul.us/login/gitea")
          assert out.startswith("https://git.lassul.us/login/oauth/authorize?") and "client_id=nixbot&" in out, out
          out = machine.succeed(
              "curl -sS -o /dev/null -w '%{http_code}' -X POST -H 'Origin: https://ci.lassul.us' "
              "https://ci.lassul.us/admin/repos/refresh"
          )
          assert out == "403", out

      # restart nixbot below: its token is read on start
      machine.systemctl("restart nixbot")
      machine.wait_until_succeeds("curl -fsS https://ci.lassul.us/health", timeout=120)

      with subtest("a tagged repository is enabled and gets the webhook, an untagged one not"):
          cli("admin user create --username lass --email lass@lassul.us --random-password --must-change-password=false --admin")
          token = cli("admin user generate-access-token --username lass --token-name test --scopes all --raw").strip()
          api = f"curl -fsS -H 'Authorization: token {token}' -H 'Content-Type: application/json'"
          for repo in ["test", "other"]:
              machine.succeed(f"{api} -d '{{\"name\": \"{repo}\"}}' https://git.lassul.us/api/v1/user/repos")
              machine.succeed(
                  f"{api} -X PUT -d '{{\"permission\": \"admin\"}}' "
                  f"https://git.lassul.us/api/v1/repos/lass/{repo}/collaborators/nixbot"
              )
          machine.succeed(
              f"{api} -X PUT -d '{{\"topics\": [\"build-with-buildbot\"]}}' https://git.lassul.us/api/v1/repos/lass/test/topics"
          )
          machine.succeed(
              "git init -b master /tmp/repo && cp ${flake} /tmp/repo/flake.nix && cd /tmp/repo && git add flake.nix && "
              "git -c user.name=t -c user.email=t@example.org commit -m one && "
              f"git push https://lass:{token}@git.lassul.us/lass/test.git master"
          )
          # the first discovery that finds repositories imports the topic
          machine.systemctl("restart nixbot")
          machine.wait_until_succeeds(
              f"{api} https://git.lassul.us/api/v1/repos/lass/test/hooks "
              "| jq -e '.[] | select(.active and .config.url == \"https://ci.lassul.us/webhooks/gitea\")'",
              timeout=180,
          )
          repos = machine.succeed(
              "runuser -u nixbot -- psql -tA nixbot -c \"select name, enabled from projects where owner = 'lass' order by name\""
          ).split()
          assert repos == ["other|f", "test|t"], repos
          assert machine.succeed(f"{api} https://git.lassul.us/api/v1/repos/lass/other/hooks").strip() == "[]"

      with subtest("a push is evaluated, built here and reported to Gitea"):
          machine.succeed(
              "cd /tmp/repo && git -c user.name=t -c user.email=t@example.org commit --allow-empty -m two && "
              f"git push https://lass:{token}@git.lassul.us/lass/test.git master"
          )
          sha = machine.succeed("git -C /tmp/repo rev-parse master").strip()

          def statuses():
              out = machine.succeed(f"{api} https://git.lassul.us/api/v1/repos/lass/test/statuses/{sha}")
              print(out)
              # newest first
              return {s["context"]: s["status"] for s in reversed(json.loads(out))}

          retry(lambda _: {k: statuses().get(k) for k in ["nixbot/nix-eval", "nixbot/nix-build"]} == {
              "nixbot/nix-eval": "success",
              "nixbot/nix-build": "success",
          }, timeout_seconds=300)
          machine.succeed("ls /nix/store/*-hello | grep -q .")

      with subtest("backup: a database dump"):
          machine.succeed("${preBackup}")
          machine.succeed("zcat /var/backup/postgresql/nixbot.sql.gz | grep 'CREATE TABLE public.projects' > /dev/null")
    '';
}
