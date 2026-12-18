# ./default.nix behind configs/nginx.nix with a self-signed certificate and
# a stub of id.lassul.us (discovery, token, userinfo; the client secret it
# accepts is the one in the app's env file): the login source added on the
# first start with the env file and updated on later ones, the login page
# going straight to id.lassul.us, accounts created and found by `sub` only,
# no local sign up or password login, and git over the built-in SSH server
# (from another machine, through the firewall) and HTTPS, robots.txt and
# Anubis in front of the web pages but not of git and the API.
{ pkgs }:
let
  envFile = "/var/lib/zitadel-apps/gitea-web.env";
  certs = pkgs.runCommand "gitea-test-certs" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=git.lassul.us \
      -addext "subjectAltName=DNS:git.lassul.us,DNS:id.lassul.us" \
      -keyout $out/key.pem -out $out/cert.pem
  '';
  tls = {
    sslCertificate = "${certs}/cert.pem";
    sslCertificateKey = "${certs}/key.pem";
  };

  # users by the name in /tmp/idp-user; the code and access token are that name
  idp = pkgs.writers.writePython3 "idp" { flakeIgnore = [ "E501" ]; } ''
    import base64
    import json
    import time
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    from urllib.parse import parse_qs, urlencode, urlparse

    ISSUER = "https://id.lassul.us"
    USERS = {
        "lass": {"sub": "1001", "preferred_username": "lass", "email": "lass@lassul.us"},
        # the same person after renaming at the IdP
        "renamed": {"sub": "1001", "preferred_username": "lassulus", "email": "new@lassul.us"},
        # someone else with lass's name and email address
        "imposter": {"sub": "2002", "preferred_username": "lass", "email": "lass@lassul.us"},
    }


    def client():
        env = dict(line.split("=", 1) for line in open("${envFile}").read().split())
        return env["CLIENT_ID"], env["CLIENT_SECRET"]


    def b64(data):
        return base64.urlsafe_b64encode(json.dumps(data).encode()).decode().rstrip("=")


    class Handler(BaseHTTPRequestHandler):
        def reply(self, status, body, headers=()):
            data = json.dumps(body).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            for name, value in headers:
                self.send_header(name, value)
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            url = urlparse(self.path)
            if url.path == "/.well-known/openid-configuration":
                self.reply(200, {
                    "issuer": ISSUER,
                    "authorization_endpoint": ISSUER + "/oauth/v2/authorize",
                    "token_endpoint": ISSUER + "/oauth/v2/token",
                    "userinfo_endpoint": ISSUER + "/oidc/v1/userinfo",
                    "jwks_uri": ISSUER + "/oauth/v2/keys",
                    "response_types_supported": ["code"],
                })
            elif url.path == "/oauth/v2/authorize":
                query = parse_qs(url.query)
                assert query["client_id"] == [client()[0]], query
                user = open("/tmp/idp-user").read().strip()
                target = query["redirect_uri"][0] + "?" + urlencode({"code": user, "state": query["state"][0]})
                self.reply(302, {}, [("Location", target)])
            elif url.path == "/oidc/v1/userinfo":
                user = USERS[self.headers["Authorization"].removeprefix("Bearer ")]
                self.reply(200, {**user, "email_verified": True, "name": user["preferred_username"]})
            else:
                self.reply(404, {})

        def do_POST(self):
            form = parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode())
            client_id, secret = client()
            if self.headers.get("Authorization") != "Basic " + base64.b64encode(f"{client_id}:{secret}".encode()).decode():
                return self.reply(401, {"error": "invalid_client"})
            code = form["code"][0]
            claims = {**USERS[code], "iss": ISSUER, "aud": client_id, "iat": int(time.time()), "exp": int(time.time()) + 3600}
            self.reply(200, {
                "access_token": code,
                "token_type": "Bearer",
                "expires_in": 3600,
                "id_token": b64({"alg": "none"}) + "." + b64(claims) + ".x",
            })


    ThreadingHTTPServer(("127.0.0.1", 9000), Handler).serve_forever()
  '';
in
pkgs.testers.runNixOSTest {
  name = "gitea";
  nodes.machine =
    { lib, ... }:
    {
      imports = [
        ../../../modules/ports.nix
        ../../../modules/zitadel
        ../../nginx.nix
        ./default.nix
      ];
      # modules/backup.nix needs modules/secrets; only the state is used here
      options.lass.backup.state = lib.mkOption { type = lib.types.attrsOf lib.types.anything; };
      config = {
        networking.hosts."127.0.0.1" = [
          "git.lassul.us"
          "id.lassul.us"
        ];
        security.pki.certificateFiles = [ "${certs}/cert.pem" ];
        services.nginx.virtualHosts."git.lassul.us" = tls // {
          enableACME = lib.mkForce false;
        };
        services.nginx.virtualHosts."id.lassul.us" = tls // {
          forceSSL = true;
          locations."/".proxyPass = "http://127.0.0.1:9000";
        };
        systemd.services.idp = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = idp;
        };
        environment.systemPackages = [ pkgs.jq ];
        virtualisation.memorySize = 2048;
      };
    };
  nodes.client =
    { nodes, ... }:
    {
      networking.hosts.${nodes.machine.networking.primaryIPAddress} = [ "git.lassul.us" ];
      security.pki.certificateFiles = [ "${certs}/cert.pem" ];
      environment.systemPackages = [
        pkgs.git
        pkgs.openssh
      ];
    };

  testScript =
    { nodes, ... }:
    let
      gitea = nodes.machine.services.gitea.package;
      backup = nodes.machine.lass.backup.state.gitea;
      preBackup = pkgs.writeShellScript "pre-backup" backup.preBackup;
    in
    ''
      import re

      def cli(args):
          return machine.succeed(
              "sudo -u gitea env GITEA_WORK_DIR=/var/lib/gitea GITEA_CUSTOM=/var/lib/gitea/custom "
              f"HOME=/var/lib/gitea ${gitea}/bin/gitea {args}"
          )

      def psql(query):
          return machine.succeed(f"sudo -u postgres psql -tA gitea <<'EOF'\n{query}\nEOF").strip()

      def sources():
          return [line.split()[1] for line in cli("admin auth list").splitlines()[1:]]

      def set_client(secret):
          machine.succeed(
              "mkdir -p /var/lib/zitadel-apps && "
              f"printf 'CLIENT_ID=gitea-client\\nCLIENT_SECRET={secret}\\n' > ${envFile} && "
              "chown gitea ${envFile} && chmod 600 ${envFile} && systemctl restart gitea"
          )
          machine.wait_for_unit("gitea.service")
          machine.wait_until_succeeds("curl -fsS https://git.lassul.us/api/healthz")

      def login(user):
          """The account name a login as this IdP user ends in, None without one."""
          machine.succeed(f"echo {user} > /tmp/idp-user; rm -f /tmp/jar")
          machine.succeed("curl -sSL -o /dev/null -c /tmp/jar -b /tmp/jar https://git.lassul.us/user/login")
          page = machine.succeed("curl -sS -b /tmp/jar https://git.lassul.us/")
          name = re.search(r'data-signed-in-username="([^"]*)"', page)
          return name and name[1]

      start_all()
      machine.wait_for_unit("gitea.service")
      machine.wait_for_unit("idp.service")
      machine.wait_for_open_port(${toString nodes.machine.services.gitea.settings.server.HTTP_PORT})

      with subtest("nginx proxies, no login source without the env file"):
          machine.succeed("curl -fsS https://git.lassul.us/api/healthz")
          assert sources() == [], sources()

      with subtest("the source added with the env file, updated on restarts"):
          set_client("first")
          assert sources() == ["id.lassul.us"], sources()
          machine.systemctl("restart gitea")
          machine.wait_for_unit("gitea.service")
          assert sources() == ["id.lassul.us"], sources()
          machine.fail("journalctl -u gitea | grep 'login source id.lassul.us not set'")

      with subtest("the login page goes to id.lassul.us"):
          out = machine.succeed("curl -sS -o /dev/null -w '%{redirect_url}' https://git.lassul.us/user/login")
          assert out == "https://git.lassul.us/user/oauth2/id.lassul.us", out

      with subtest("no local sign up, no password login"):
          machine.succeed("curl -fsS https://git.lassul.us/user/sign_up | grep 'Registration is disabled' > /dev/null")
          out = machine.succeed(
              "curl -sS -o /dev/null -w '%{http_code}' -d user_name=x -d email=x@example.org "
              "-d password=password1234 -d retype=password1234 https://git.lassul.us/user/sign_up"
          )
          assert out == "403", out
          out = machine.succeed(
              "curl -sS -o /dev/null -w '%{http_code}' -d user_name=x -d password=y https://git.lassul.us/user/login"
          )
          assert out == "403", out

      with subtest("logins: an account per sub, the first one admin"):
          assert login("lass") == "lass"
          assert psql('select name, is_admin, login_name from "user"') == "lass|t|1001"
          # the same sub, renamed at the IdP: the same account
          assert login("renamed") == "lass"
          # another sub with the same name and email: no account, no link
          assert login("imposter") is None
          assert psql('select count(*) from "user"') == "1"
          assert psql("select count(*) from external_login_user where external_id = '2002'") == "0"

      with subtest("a new client secret is used after the restart"):
          set_client("second")
          assert login("lass") == "lass"

      with subtest("git over SSH through the firewall and over HTTPS"):
          token = cli("admin user generate-access-token --username lass --scopes all --raw").strip()
          api = f"curl -fsS -H 'Authorization: token {token}' -H 'Content-Type: application/json'"
          machine.succeed(f"{api} -d '{{\"name\": \"test\"}}' https://git.lassul.us/api/v1/user/repos")
          client.succeed("mkdir -p /root/.ssh && ssh-keygen -t ed25519 -N ''' -f /root/.ssh/id_ed25519")
          key = client.succeed("cat /root/.ssh/id_ed25519.pub").strip()
          machine.succeed(f"{api} -d '{{\"title\": \"client\", \"key\": \"{key}\"}}' https://git.lassul.us/api/v1/user/keys")
          client.wait_until_succeeds("ssh-keyscan -p ${toString nodes.machine.services.gitea.settings.server.SSH_PORT} git.lassul.us > /root/.ssh/known_hosts", timeout=60)
          clone_url = machine.succeed(f"{api} https://git.lassul.us/api/v1/repos/lass/test | jq -r .ssh_url").strip()
          assert clone_url == "ssh://git@git.lassul.us:${toString nodes.machine.services.gitea.settings.server.SSH_PORT}/lass/test.git", clone_url
          client.succeed(
              "git init -b main /tmp/repo && cd /tmp/repo && "
              "git -c user.name=t -c user.email=t@example.org commit --allow-empty -m one && "
              f"git push {clone_url} main"
          )
          client.succeed(
              "cd /tmp/repo && git -c user.name=t -c user.email=t@example.org commit --allow-empty -m two && "
              f"git push https://lass:{token}@git.lassul.us/lass/test.git main"
          )
          out = machine.succeed(f"{api} https://git.lassul.us/api/v1/repos/lass/test/commits | jq -r '.[].commit.message'")
          assert out.split() == ["two", "one"], out
          # stored on the data dir
          machine.succeed("test -d /var/lib/gitea/repositories/lass/test.git")

      with subtest("crawlers: robots.txt, Anubis in front of the web pages, git and the API direct"):
          browser = "-A 'Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0'"
          machine.succeed(f"curl -fsS {browser} https://git.lassul.us/robots.txt | grep -x 'Disallow: /\\*/\\*/blame/'")
          page = machine.succeed(f"curl -fsS {browser} https://git.lassul.us/lass/test")
          assert "anubis_challenge" in page and "Access Denied" not in page, page
          # the krebs look
          assert "<title>hello! robot?" in page and "https://github.com/krebs" in page, page
          machine.succeed("curl -fsS https://git.lassul.us/.within.website/x/xess/xess.min.css | cmp - ${./anubis.css}")
          out = machine.succeed(
              "curl -fsS -o /dev/null -w '%{content_type}' "
              "https://git.lassul.us/.within.website/x/cmd/anubis/static/img/happy.webp"
          )
          assert out == "image/svg+xml", out
          page = machine.succeed("curl -sS -A 'Mozilla/5.0 (compatible; GPTBot/1.2; +https://openai.com/gptbot)' https://git.lassul.us/lass/test")
          assert "Access Denied" in page, page
          # non-browser clients pass, and Gitea logs their address, not Anubis'
          client.succeed("curl -fsS https://git.lassul.us/lass/test | grep 'data-repo-link=\"/lass/test\"'")
          machine.succeed("journalctl -u gitea | grep 'completed GET /lass/test for ${nodes.client.networking.primaryIPAddress}:'")
          # the API and git over HTTPS skip the challenge, whatever the user agent
          machine.succeed(f"curl -fsS {browser} https://git.lassul.us/api/healthz")
          client.succeed(f"git -c http.userAgent={browser.split(maxsplit=1)[1]} clone https://git.lassul.us/lass/test.git /tmp/clone")
          assert client.succeed("git -C /tmp/clone log --format=%s").split() == ["two", "one"]

      with subtest("backup: the data dir and a database dump"):
          assert ${builtins.toJSON (builtins.toJSON backup.folders)} == '["/var/lib/gitea"]'
          machine.succeed("${preBackup}")
          machine.succeed("zcat /var/backup/postgresql/gitea.sql.gz | grep 'CREATE TABLE public.login_source' > /dev/null")
    '';
}
