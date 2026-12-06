# ./server.nix with test secrets and a stub of GitHub: a fresh database
# migrated and the admins set (again without changes on a restart), the web
# server answering for its host name behind a TLS proxy, only admins
# creating elections, Helios' GitHub login with a GitHub App's answers,
# helios-voters resolving the ids of a list to current logins, and the task
# worker loading that voter file.
{ pkgs, helios-server }:
let
  secrets = pkgs.writeText "helios-test.env" ''
    SECRET_KEY=test-secret-key
    EMAIL_OPTOUT_SECRET=test-optout-secret
    GH_CLIENT_ID=test-client
    GH_CLIENT_SECRET=test-client-secret
  '';
  voters = pkgs.writers.writePython3Bin "helios-voters" {
    libraries = with pkgs.python3Packages; [
      pyjwt
      cryptography
    ];
    flakeIgnore = [ "E501" ];
  } ./voters.py;
  # the GitHub App's private key, and one of another app
  keys = pkgs.runCommand "github-app-keys" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl genrsa -out $out/app.pem 2048
    openssl rsa -in $out/app.pem -pubout -out $out/app.pub
    openssl genrsa -out $out/other.pem 2048
  '';
  # GitHub as far as Helios and helios-voters use it, with a GitHub App's
  # answers: an empty scope in the token response, /user/emails only with
  # the email permission, and the app (id 12345, owned by Lassulus)
  # installed on its owner's, another account and the NixOS org (whose
  # team "locked" it may not read). 1001 renamed alice-old to Alice-New,
  # 1003 was deleted; the first lookup of 1002 hits the rate limit. The
  # committers repo lists alice-new (case aside) and gone-user, freed.
  github = pkgs.writeScript "github" ''
    #!${
      pkgs.python3.withPackages (ps: [
        ps.pyjwt
        ps.cryptography
      ])
    }/bin/python3
    import io, json, tarfile, time, urllib.parse
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    import base64, jwt

    CLIENT = "Basic " + base64.b64encode(b"test-client:test-client-secret").decode()
    PUBLIC_KEY = open("${keys}/app.pub").read()
    INSTALLATION_TOKEN = "Bearer ghs_installation"
    ORG_TOKEN = "Bearer ghs_nixos"
    LOGINS = {1001: "Alice-New", 1002: "bob-2", 4242: "Lassulus"}
    COMMITTERS = ["alice-new", "bob-2", "gone-user"]
    ELIGIBLE = (
        "githubId,githubUsername,email\n"
        "1001,alice-old,alice@mail.example\n"
        "1002,bob-2,bob@mail.example\n"
        "1003,carol,carol@mail.example\n"
        "1001,alice-old,alice@mail.example\n"
    )
    limited = set()

    class Handler(BaseHTTPRequestHandler):
        def reply(self, status, body, headers=()):
            data = body if isinstance(body, bytes) else body.encode() if isinstance(body, str) else json.dumps(body).encode()
            self.send_response(status)
            self.send_header("Content-Length", str(len(data)))
            for name, value in headers:
                self.send_header(name, value)
            self.end_headers()
            self.wfile.write(data)

        def app(self):
            """Whether the request carries a JWT of the app."""
            try:
                claims = jwt.decode(self.headers.get("Authorization", "").removeprefix("Bearer "),
                                    PUBLIC_KEY, algorithms=["RS256"])
            except jwt.InvalidTokenError:
                return False
            return claims["iss"] == "12345" and claims["exp"] - claims["iat"] <= 600

        def do_GET(self):
            path = urllib.parse.urlsplit(self.path).path
            # the app's installation token, or a personal access token
            installation = self.headers.get("Authorization") in (INSTALLATION_TOKEN, "Bearer pat-test")
            if path == "/eligible.csv":
                return self.reply(200, ELIGIBLE)
            if path.startswith("/app"):
                if not self.app():
                    return self.reply(401, {"message": "A JSON web token could not be decoded"})
                if path == "/app":
                    return self.reply(200, {"slug": "vote-test", "owner": {"login": "Lassulus"}})
                if path == "/app/installations":
                    return self.reply(200, [{"id": 7, "account": {"login": "someone-else"}},
                                            {"id": 42, "account": {"login": "lassulus"}},
                                            {"id": 99, "account": {"login": "NixOS"}}])
            if path.startswith("/orgs/"):
                if self.headers.get("Authorization") != ORG_TOKEN:
                    return self.reply(401, {"message": "Bad credentials"})
                if path == "/orgs/NixOS/teams/locked":
                    return self.reply(403, {"message": "Resource not accessible by integration"})
                if path == "/orgs/NixOS/teams/sc":
                    return self.reply(200, {"slug": "sc"})
                if path == "/orgs/NixOS/teams/sc/members":
                    return self.reply(200, [{"login": "Alice-New", "id": 1001}, {"login": "Lassulus", "id": 4242}])
                return self.reply(404, {"message": "Not Found"})
            if path == "/nixpkgs-committers.tar.gz":
                # as codeload.github.com has it: empty files named by login
                archive = io.BytesIO()
                with tarfile.open(fileobj=archive, mode="w:gz") as tar:
                    for name in ["README.md"] + [f"members/{login}" for login in COMMITTERS]:
                        tar.addfile(tarfile.TarInfo(f"nixpkgs-committers-main/{name}"), io.BytesIO())
                return self.reply(200, archive.getvalue())
            if path.startswith("/users/") and not installation:
                return self.reply(401, {"message": "Bad credentials"})
            if path.startswith("/users/"):
                login = path[7:].lower()
                for github_id, current in LOGINS.items():
                    if current.lower() == login:
                        return self.reply(200, {"login": current, "id": github_id})
                return self.reply(404, {"message": "Not Found"})
            if path == "/rate_limit" or path.startswith("/user/") and path[6:].isdigit():
                if not installation:
                    return self.reply(401, {"message": "Bad credentials"})
            if path == "/rate_limit":
                return self.reply(200, {"resources": {"core": {"limit": 5000, "remaining": 5000, "reset": 0, "used": 0}}})
            if path.startswith("/user/") and path[6:].isdigit():
                github_id = int(path[6:])
                if github_id == 1002 and github_id not in limited:
                    limited.add(github_id)
                    return self.reply(403, {"message": "API rate limit exceeded"}, [
                        ("X-RateLimit-Remaining", "0"), ("X-RateLimit-Reset", str(int(time.time()) + 2))])
                if github_id not in LOGINS:
                    return self.reply(404, {"message": "Not Found"})
                return self.reply(200, {"login": LOGINS[github_id], "id": github_id, "email": None})
            token = self.headers.get("Authorization", "").removeprefix("Bearer ")
            if path == "/user":
                return self.reply(200, {"login": "Alice-New", "id": 1001, "name": "Alice"})
            if path == "/user/emails":
                if token != "token-ok":
                    return self.reply(403, {"message": "Resource not accessible by integration"})
                return self.reply(200, [{"email": "alice@mail.example", "primary": True, "verified": True}])
            self.reply(404, {})

        def do_POST(self):
            if self.path.startswith("/app/installations/"):
                if not self.app():
                    return self.reply(401, {"message": "A JSON web token could not be decoded"})
                tokens = {"/app/installations/42/access_tokens": "ghs_installation",
                          "/app/installations/99/access_tokens": "ghs_nixos"}
                if self.path not in tokens:
                    return self.reply(404, {"message": "Not Found"})
                return self.reply(201, {"token": tokens[self.path], "expires_at": "2099-01-01T00:00:00Z"})
            assert self.path == "/login/oauth/access_token", self.path
            form = urllib.parse.parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode())
            body_auth = form.get("client_id") == ["test-client"] and form.get("client_secret") == ["test-client-secret"]
            if self.headers.get("Authorization") != CLIENT and not body_auth:
                return self.reply(200, {"error": "incorrect_client_credentials"})
            assert form["redirect_uri"] == ["https://vote.example.org/auth/after/"], form
            self.reply(200, {"access_token": "token-" + form["code"][0], "token_type": "bearer", "scope": "",
                             "expires_in": 28800, "refresh_token": "refresh"})

    ThreadingHTTPServer(("127.0.0.1", 8081), Handler).serve_forever()
  '';
  # Helios' GitHub login (helios_auth/auth_systems/github.py) against the
  # stub, after GitHub sent the browser back with the code in $CODE
  githubLogin = pkgs.writeText "github-login.py" ''
    import os
    from django.contrib.sessions.backends.db import SessionStore
    from django.test import RequestFactory
    from requests_oauthlib import OAuth2Session
    from helios_auth.auth_systems import github
    from helios_auth.utils import AuthenticationError

    os.environ["OAUTHLIB_INSECURE_TRANSPORT"] = "1"
    github.TOKEN_URL = "http://127.0.0.1:8081/login/oauth/access_token"
    get = OAuth2Session.get
    OAuth2Session.get = lambda self, url, **kw: get(self, url.replace("https://api.github.com", "http://127.0.0.1:8081"), **kw)

    request = RequestFactory().get("/auth/after/", {"code": os.environ["CODE"], "state": "s"})
    request.session = SessionStore()
    request.session["gh_oauth_state"] = "s"
    request.session["gh_redirect_uri"] = "https://vote.example.org/auth/after/"
    try:
        print("RESULT user", github.get_user_info_after_auth(request)["user_id"])
    except AuthenticationError as e:
        print("RESULT refused", e)
    except Warning as e:
        print("RESULT warning", e)
  '';
  # an election by the admin, and /tmp/voters.csv uploaded as in the UI
  uploadVoters = pkgs.writeText "upload-voters.py" ''
    import uuid
    from django.core.files.uploadedfile import SimpleUploadedFile
    from helios import tasks
    from helios.models import Election
    from helios_auth.models import User

    election, _ = Election.get_or_create(
        short_name="test", name="test", description="", election_type="election",
        uuid=str(uuid.uuid4()), admin=User.get_by_type_and_id("github", "lassulus"))
    with open("/tmp/voters.csv", "rb") as f:
        voter_file = election.add_voters_file(SimpleUploadedFile("voters.csv", f.read()))
    tasks.voter_file_process.enqueue(voter_file_id=voter_file.id)
  '';
  # lib.teams as nixpkgs has it: members are maintainers with a githubId
  # (or, in old entries, none)
  nixpkgs = pkgs.writeTextDir "flake.nix" ''
    {
      outputs = _: {
        lib.teams.sc.members = [
          { github = "alice-old"; githubId = 1001; }
          { github = "carol"; githubId = 1003; }
          { github = "no-id"; }
        ];
      };
    }
  '';
in
pkgs.testers.runNixOSTest {
  name = "helios";
  nodes.machine = {
    imports = [
      (import ./server.nix {
        package = helios-server;
        url = "https://vote.example.org";
        listen = "127.0.0.1:8000";
        admins = [ "Lassulus" ];
        environmentFiles = [ secrets ];
      })
    ];
    environment.systemPackages = [ voters ];
    nix.settings.experimental-features = [
      "nix-command"
      "flakes"
    ];
    systemd.services.github = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = github;
    };
    virtualisation.memorySize = 2048;
  };

  testScript = ''
    def psql(query):
        return machine.succeed(f"sudo -u postgres psql -tA helios -c \"{query}\"").strip()

    machine.wait_for_unit("helios.service")
    machine.wait_for_unit("helios-worker.service")
    machine.wait_for_open_port(8000)

    def manage(args, extra=""):
        env = "$(systemctl show -p Environment helios.service | sed 's/^Environment=//')"
        return machine.succeed(f"sudo -u helios env {env} $(cat ${secrets}) {extra} ${helios-server}/bin/helios-manage {args}")

    with subtest("migrated, nothing left over, the admin set"):
        machine.succeed("systemctl is-active helios-setup.service")
        manage("migrate --check")
        admins = psql("select user_id || ':' || admin_p from helios_auth_user")
        assert admins == "Lassulus:true", admins

    with subtest("admins: a dropped one loses the flag, a renamed case keeps one user"):
        psql("insert into helios_auth_user (user_type, user_id, name, info, admin_p) values ('github', 'old-admin', 'x', '{}', true)")
        psql("update helios_auth_user set user_id = 'lassulus' where user_id = 'Lassulus'")
        machine.succeed("systemctl restart helios-setup.service")
        admins = psql("select user_id || ':' || admin_p from helios_auth_user order by user_id")
        assert admins == "lassulus:true\nold-admin:false", admins

    with subtest("the front page and the GitHub login, behind TLS"):
        # restarted with helios-setup
        machine.wait_for_open_port(8000)
        page = machine.succeed("curl -fsS -H 'Host: vote.example.org' -H 'X-Forwarded-Proto: https' http://127.0.0.1:8000/")
        assert "Helios" in page, page[:500]
        # plain HTTP goes to HTTPS
        machine.succeed("curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' -H 'Host: vote.example.org' http://127.0.0.1:8000/ | grep -x '301 https://vote.example.org/'")
        # other host names: 400
        machine.succeed("curl -sS -o /dev/null -w '%{http_code}' -H 'Host: other.example.org' -H 'X-Forwarded-Proto: https' http://127.0.0.1:8000/ | grep -x 400")
        # only GitHub; its start sends to github.com with our client and callback
        start = machine.succeed("curl -sS -o /dev/null -w '%{redirect_url}' -H 'Host: vote.example.org' -H 'X-Forwarded-Proto: https' http://127.0.0.1:8000/auth/start/github")
        assert start.startswith("https://github.com/login/oauth/authorize?"), start
        assert "client_id=test-client" in start, start
        assert "redirect_uri=https%3A%2F%2Fvote.example.org%2Fauth%2Fafter%2F" in start, start
        # passwords are off: back to the login page
        machine.succeed("curl -sS -o /dev/null -D - -H 'Host: vote.example.org' -H 'X-Forwarded-Proto: https' http://127.0.0.1:8000/auth/start/password | grep -i '^location: /auth/.$'")
        # static files (the booth)
        # (grep without -q reads it all: an early exit would fail curl)
        machine.succeed("curl -fsS -H 'Host: vote.example.org' -H 'X-Forwarded-Proto: https' http://127.0.0.1:8000/booth/single-ballot-verify.html | grep -i ballot > /dev/null")

    with subtest("only admins create elections"):
        def new_election(login):
            """Status of the new election form for a session of this GitHub login."""
            key = manage(
                "shell -c \"from django.contrib.sessions.backends.db import SessionStore; "
                f"s = SessionStore(); s['user'] = {{'type': 'github', 'user_id': '{login}'}}; s.create(); print(s.session_key)\""
            ).strip().splitlines()[-1]
            return machine.succeed(
                f"curl -sS -o /dev/null -w '%{{http_code}}' -H 'Cookie: sessionid={key}' "
                "-H 'Host: vote.example.org' -H 'X-Forwarded-Proto: https' http://127.0.0.1:8000/helios/elections/new"
            )
        psql("insert into helios_auth_user (user_type, user_id, name, info, admin_p) values ('github', 'someone', 'x', '{}', false)")
        assert new_election("someone") == "403"
        # the admin, whatever the case of the login
        assert new_election("LASSULUS") == "200"
        # no session: to the login
        machine.succeed("curl -sS -o /dev/null -w '%{http_code}' -H 'Host: vote.example.org' -H 'X-Forwarded-Proto: https' http://127.0.0.1:8000/helios/elections/new | grep -x 302")

    with subtest("GitHub login with a GitHub App"):
        machine.wait_for_open_port(8081)
        def login(code, relax=True):
            extra = f"CODE={code}" + ("" if relax else " OAUTHLIB_RELAX_TOKEN_SCOPE=")
            out = manage("shell -c \"exec(open('${githubLogin}').read())\"", extra)
            return [line for line in out.splitlines() if line.startswith("RESULT ")][-1]
        result = login("ok")
        assert result == "RESULT user Alice-New", result
        # without the app's email permission, no login
        result = login("noemail")
        assert result.startswith("RESULT refused GitHub didn't send back your email addresses"), result
        # what OAUTHLIB_RELAX_TOKEN_SCOPE is for
        result = login("ok", relax=False)
        assert "Scope has changed" in result, result

    with subtest("helios-voters: current logins from the ids"):
        voters = "GITHUB_API_URL=http://127.0.0.1:8081 GITHUB_APP_ID=12345 GITHUB_APP_KEY_FILE=${keys}/app.pem helios-voters"
        eligible = f"{voters} eligible http://127.0.0.1:8081/eligible.csv"
        # another app's key: GitHub refuses the app's token, nothing out
        status, out = machine.execute(f"{eligible.replace('/app.pem', '/other.pem')} 2>/tmp/err")
        assert status != 0 and out == "", (status, out)
        machine.succeed("grep -q 'the app: HTTP 401' /tmp/err")
        out = machine.succeed(f"{eligible} 2>/tmp/err > /tmp/voters.csv; cat /tmp/voters.csv")
        # renamed: the new login; deleted: left out; each once
        assert out == "github,Alice-New\ngithub,bob-2\n", out
        err = machine.succeed("cat /tmp/err")
        assert "rate limited" in err and "1 accounts no longer exist" in err and "1003" in err, err
        assert "mail.example" not in out + err
        # GITHUB_TOKEN instead of the app: the same list
        out = machine.succeed(f"GITHUB_TOKEN=pat-test {eligible}")
        assert out == "github,Alice-New\ngithub,bob-2\n", out
        # no source: the usage, nothing out
        status, out = machine.execute(f"{voters} 2>/tmp/err")
        assert status != 0 and out == "", (status, out)
        machine.succeed("grep -q 'github-team ORG/SLUG' /tmp/err")

    with subtest("helios-voters: the committers repo, logins checked"):
        out = machine.succeed(f"HELIOS_VOTERS_COMMITTERS_URL=http://127.0.0.1:8081/nixpkgs-committers.tar.gz {voters} committers 2>/tmp/err")
        assert out == "github,Alice-New\ngithub,bob-2\n", out
        machine.succeed("grep -q '1 accounts no longer exist.*gone-user' /tmp/err")

    with subtest("helios-voters: a nixpkgs team, by githubId"):
        machine.succeed("cp -r ${nixpkgs} /tmp/nixpkgs && chmod -R u+w /tmp/nixpkgs")
        out = machine.succeed(f"HELIOS_VOTERS_NIXPKGS=path:/tmp/nixpkgs {voters} nixpkgs-team sc 2>/tmp/err")
        assert out == "github,Alice-New\n", out
        err = machine.succeed("cat /tmp/err")
        assert "without a githubId, skipped: no-id" in err and "1003" in err, err
        status, out = machine.execute(f"HELIOS_VOTERS_NIXPKGS=path:/tmp/nixpkgs {voters} nixpkgs-team nope 2>/tmp/err")
        assert status != 0 and out == "", (status, out)
        machine.succeed("grep -q 'no team nope' /tmp/err")

    with subtest("helios-voters: a GitHub team, as the app's installation on the org"):
        out = machine.succeed(f"{voters} github-team NixOS/sc")
        assert out == "github,Alice-New\ngithub,Lassulus\n", out
        # not installed on that org
        status, out = machine.execute(f"{voters} github-team OtherOrg/sc 2>/tmp/err")
        assert status != 0 and out == "", (status, out)
        machine.succeed("grep -q 'not installed on OtherOrg; an owner of OtherOrg has to install it (organization permission Members: read)' /tmp/err")
        # installed, but without Members: read
        status, out = machine.execute(f"{voters} github-team NixOS/locked 2>/tmp/err")
        assert status != 0 and out == "", (status, out)
        machine.succeed("grep -q 'needs the organization permission Members: read' /tmp/err")

    with subtest("the worker loads that voter file, voters matched by login"):
        machine.succeed("chmod a+r /tmp/voters.csv")
        manage("shell -c \"exec(open('${uploadVoters}').read())\"")
        machine.wait_until_succeeds(
            "sudo -u postgres psql -tA helios -c 'select num_voters from helios_voterfile where processing_finished_at is not null' | grep -x 2",
            timeout=60,
        )
        voters = psql("select u.user_id from helios_voter v join helios_auth_user u on v.user_id = u.id order by u.user_id")
        assert voters == "Alice-New\nbob-2", voters
  '';
}
