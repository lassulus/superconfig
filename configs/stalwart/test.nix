# configs/stalwart/server.nix and ./webmail.nix with test data and a stub of
# Zitadel (discovery, introspection): the plan applied before the start and
# again without changes, app passwords created once into token files and
# used for IMAP, SMTP and CalDAV, bearer tokens via introspection, relay
# from localhost, catch-all, copies, a list with an outside member (envelope
# sender rewritten), DKIM signing, the mailbox and calendar shares, and
# Bulwark serving its login page with Stalwart reachable.
{
  pkgs,
  stalwart,
  bulwark,
}:
let
  domain = "example.org";
  issuer = "http://127.0.0.1:9000";
  tokenDir = "/var/lib/stalwart-tokens";
  secrets =
    pkgs.runCommand "stalwart-test-secrets"
      {
        nativeBuildInputs = [
          pkgs.mkpasswd
          pkgs.openssl
        ];
      }
      ''
        mkdir $out
        printf adminpw > $out/admin-password
        printf 'STALWART_RECOVERY_ADMIN=admin:%s\n' "$(printf adminpw | mkpasswd -sm bcrypt)" > $out/admin.env
        echo "team@${domain} out@example.net" > $out/team
        printf 'OAUTH_CLIENT_ID=client\nOAUTH_CLIENT_SECRET=secret\n' > $out/oidc.env
        openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=mail.${domain} \
          -keyout $out/tls-key -out $out/tls-cert
        openssl genrsa -out $out/dkim 2048
      '';

  idp = pkgs.writers.writePython3 "idp" { flakeIgnore = [ "E501" ]; } ''
    import base64
    import json
    from http.server import BaseHTTPRequestHandler, HTTPServer
    from urllib.parse import parse_qs

    ISSUER = "${issuer}"
    CLIENT = "Basic " + base64.b64encode(b"client:secret").decode()
    DISCOVERY = {
        "issuer": ISSUER,
        "authorization_endpoint": ISSUER + "/oauth/v2/authorize",
        "token_endpoint": ISSUER + "/oauth/v2/token",
        "introspection_endpoint": ISSUER + "/oauth/v2/introspect",
        "userinfo_endpoint": ISSUER + "/oidc/v1/userinfo",
        "end_session_endpoint": ISSUER + "/oidc/v1/end_session",
        "jwks_uri": ISSUER + "/oauth/v2/keys",
        "response_types_supported": ["code"],
        "grant_types_supported": ["authorization_code", "refresh_token"],
        "code_challenge_methods_supported": ["S256"],
    }


    class Handler(BaseHTTPRequestHandler):
        def reply(self, status, res):
            data = json.dumps(res).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            if self.path == "/.well-known/openid-configuration":
                self.reply(200, DISCOVERY)
            elif self.path == "/oauth/v2/keys":
                self.reply(200, {"keys": []})
            else:
                self.reply(404, {})

        def do_POST(self):
            body = self.rfile.read(int(self.headers["Content-Length"]))
            token = parse_qs(body.decode()).get("token", [""])[0]
            if self.headers.get("Authorization") != CLIENT:
                return self.reply(401, {})
            res = {"active": False}
            if token == "good-token":
                # Zitadel's answer for a token of Bulwark's client
                res = {
                    "active": True,
                    "iss": ISSUER,
                    "client_id": "client",
                    "aud": ["client", "project"],
                    "scope": "openid email profile offline_access",
                    "token_type": "Bearer",
                    "email": "alice@${domain}",
                    "name": "Alice",
                }
            self.reply(200, res)


    HTTPServer(("127.0.0.1", 9000), Handler).serve_forever()
  '';
in
pkgs.testers.runNixOSTest {
  name = "stalwart";
  nodes.machine =
    { config, ... }:
    {
      imports = [
        ../../modules/ports.nix
        (import ./server.nix {
          package = stalwart;
          cli = pkgs.stalwart-cli;
          inherit domain tokenDir;
          hostname = "mail.${domain}";
          relayHosts = [
            "127.0.0.1"
            "::1"
          ];
          oidc = {
            inherit issuer;
            envFile = "${secrets}/oidc.env";
          };
          credentials = {
            tls-cert = "${secrets}/tls-cert";
            tls-key = "${secrets}/tls-key";
            dkim = "${secrets}/dkim";
            admin-password = "${secrets}/admin-password";
            admin-env = "${secrets}/admin.env";
          };
          accounts = {
            "alice@${domain}".aliases = [ "postmaster@${domain}" ];
            "bot@${domain}" = { };
            "slop@${domain}" = { };
            "id@${domain}" = { };
          };
          catchAll.${domain} = "alice@${domain}";
          # retiolum's TLD, which Stalwart refuses as a domain
          rewriteDomains."box.r" = "alice@${domain}";
          lists."team@${domain}" = {
            members = [ "alice@${domain}" ];
            externalMembersFile = "${secrets}/team";
          };
          copies."slop@${domain}" = [ "alice@${domain}" ];
          shares = [
            {
              owner = "alice@${domain}";
              grantee = "bot@${domain}";
              type = "Mailbox";
              rights = [
                "mayReadItems"
                "maySetSeen"
                "maySetKeywords"
              ];
            }
            {
              owner = "alice@${domain}";
              grantee = "slop@${domain}";
              type = "Calendar";
              rights = [
                "mayReadItems"
                "mayWriteAll"
              ];
            }
          ];
          tokens = [
            {
              account = "alice@${domain}";
              client = "imap";
            }
            {
              account = "bot@${domain}";
              client = "imap";
            }
            {
              account = "slop@${domain}";
              client = "caldav";
            }
            {
              account = "alice@${domain}";
              client = "hermes";
              permissions = [
                "authenticate"
                "davCalPropFind"
                "davCalQuery"
                "davCalGet"
                "davCalMultiGet"
                "davCalPut"
                "davCalDelete"
              ];
            }
            {
              account = "id@${domain}";
              client = "smtp";
              envVar = "SMTP_PASSWORD";
              restart = [ "token-consumer.service" ];
            }
          ];
        })
        (import ./webmail.nix {
          package = bulwark;
          jmapUrl = "http://127.0.0.1:${toString config.lass.servicePorts.stalwart-http}";
          oidc = {
            inherit issuer;
            envFile = "${secrets}/oidc.env";
          };
        })
      ];
      virtualisation.memorySize = 3072;
      virtualisation.cores = 2;
      environment.systemPackages = [
        pkgs.curl
        pkgs.python3
      ];
      systemd.services.idp = {
        wantedBy = [ "multi-user.target" ];
        before = [ "stalwart.service" ];
        serviceConfig.ExecStart = idp;
      };
      # restarted by stalwart-reconcile after a new token
      systemd.services.token-consumer.serviceConfig = {
        Type = "oneshot";
        ExecStart = "/bin/sh -c 'echo started >> /tmp/token-consumer'";
      };
    };

  testScript =
    { nodes, ... }:
    let
      http = "http://127.0.0.1:${toString nodes.machine.lass.servicePorts.stalwart-http}";
      bulwarkUrl = "http://127.0.0.1:${toString nodes.machine.lass.servicePorts.bulwark}";
    in
    ''
      import json

      def py(code):
          return machine.succeed(f"python3 - <<'EOF'\n{code}\nEOF").strip()

      def token(account, client):
          return machine.succeed(f"cat ${tokenDir}/{account}-{client}").strip()

      def imap(user, password, code):
          return py(f"""
      import imaplib, ssl
      ctx = ssl._create_unverified_context()
      m = imaplib.IMAP4_SSL("127.0.0.1", 993, ssl_context=ctx)
      m.login({user!r}, {password!r})
      {code}
      """)

      def count(user, password, mailbox="INBOX"):
          return int(imap(user, password, f"print(m.select({mailbox!r}, readonly=True)[1][0].decode())"))

      def smtp(port, sender, rcpts, subject, login=None):
          py(f"""
      import smtplib, ssl
      from email.message import EmailMessage
      msg = EmailMessage()
      msg["From"] = {sender!r}
      msg["To"] = ", ".join({rcpts!r})
      msg["Subject"] = {subject!r}
      msg.set_content("hello")
      if {port} == 465:
          s = smtplib.SMTP_SSL("127.0.0.1", 465, context=ssl._create_unverified_context())
          s.login(*{login!r})
      else:
          # a relay host's MTA may say a short name
          s = smtplib.SMTP("127.0.0.1", {port}, local_hostname="coaxmetal")
      s.send_message(msg, from_addr={sender!r}, to_addrs={rcpts!r})
      s.quit()
      """)

      def admin(method, args):
          body = json.dumps({"using": ["urn:ietf:params:jmap:core", "urn:stalwart:jmap"], "methodCalls": [[method, args, "0"]]})
          out = machine.succeed(f"curl -fsS -u admin:adminpw -H 'Content-Type: application/json' -d '{body}' ${http}/jmap/")
          return json.loads(out)["methodResponses"][0]

      machine.wait_for_unit("stalwart.service")
      machine.wait_for_open_port(993)
      machine.wait_until_succeeds("systemctl is-active stalwart-reconcile", timeout=180)
      print(machine.succeed("journalctl -u stalwart -u stalwart-reconcile --no-pager | tail -n 80"))

      with subtest("plan: only the declared listeners, applied again without changes"):
          # 443/8080/995 are defaults Stalwart creates on an empty store
          machine.fail("ss -tln | grep -E ':(443|8080|995) '")
          # a restart applies the plan again
          machine.succeed("systemctl restart stalwart")
          machine.wait_for_unit("stalwart.service")
          machine.wait_for_open_port(993)
          # reconcile: the same objects, not new ones
          accounts = admin("x:Account/query", {})
          print(accounts)
          assert len(accounts[1]["ids"]) == 4, accounts
          listeners = admin("x:NetworkListener/query", {})
          assert len(listeners[1]["ids"]) == 5, listeners

      with subtest("tokens: created once, files root-only, consumer restarted"):
          machine.succeed("test \"$(stat -c %a ${tokenDir})\" = 700")
          alice = token("alice@${domain}", "imap")
          assert alice.startswith("app_"), "not an app password"
          assert token("id@${domain}", "smtp").startswith("SMTP_PASSWORD=app_")
          machine.wait_until_succeeds("grep -q started /tmp/token-consumer")
          machine.succeed("systemctl restart stalwart-reconcile")
          assert token("alice@${domain}", "imap") == alice, "token replaced"
          # a lost file replaces the credential
          machine.succeed("rm ${tokenDir}/bot@${domain}-imap")
          machine.succeed("systemctl restart stalwart-reconcile")
          bot = token("bot@${domain}", "imap")
          assert count("bot@${domain}", bot) >= 0
          slop = token("slop@${domain}", "caldav")

      with subtest("relay from localhost, catch-all, rewritten domain, copies, lists"):
          smtp(25, "book@${domain}", ["alice@${domain}"], "direct")
          smtp(25, "book@${domain}", ["nobody@${domain}"], "catch-all")
          smtp(25, "cron@coaxmetal.r", ["root@box.r"], "rewritten")
          smtp(25, "cron@coaxmetal.r", ["slop@${domain}"], "copy")
          smtp(25, "someone@${domain}", ["team@${domain}"], "list")
          retry(lambda _: count("alice@${domain}", alice) >= 5)
          assert count("alice@${domain}", alice) == 5
          # the list's outside member: queued with the owner as envelope sender
          queue = admin("x:QueuedMessage/get", {})
          print(queue)
          assert "owner-team@${domain}" in json.dumps(queue), queue

      with subtest("authenticated submission is DKIM-signed"):
          smtp(465, "alice@${domain}", ["alice@${domain}"], "signed", ("alice@${domain}", alice))
          smtp(465, "id@${domain}", ["alice@${domain}"], "from id", ("id@${domain}", token("id@${domain}", "smtp").split("=", 1)[1]))
          retry(lambda _: count("alice@${domain}", alice) >= 7)
          headers = imap("alice@${domain}", alice, """
      m.select("INBOX", readonly=True)
      typ, ids = m.search(None, 'SUBJECT "signed"')
      print(m.fetch(ids[0].split()[0], "(BODY.PEEK[HEADER])")[1][0][1].decode())
      """)
          assert "DKIM-Signature" in headers and "s=mail" in headers, headers

      with subtest("logins: no passwords, app passwords, bearer via introspection"):
          machine.fail("curl -fsS -u alice@${domain}:wrong ${http}/jmap/session")
          machine.succeed(f"curl -fsS -u alice@${domain}:{alice} ${http}/jmap/session")
          session = json.loads(machine.succeed("curl -fsS -H 'Authorization: Bearer good-token' ${http}/jmap/session"))
          assert session["username"] == "alice@${domain}", session
          machine.fail("curl -fsS -H 'Authorization: Bearer bad-token' ${http}/jmap/session")
          print(py("""
      import imaplib, ssl
      m = imaplib.IMAP4_SSL("127.0.0.1", 993, ssl_context=ssl._create_unverified_context())
      print(m.authenticate("OAUTHBEARER",
          lambda _: b"n,a=alice@${domain},\\x01auth=Bearer good-token\\x01\\x01"))
      """))

      with subtest("calendar: PUT as owner and as slop (shared)"):
          cal = "${http}/dav/cal/alice%40${domain}/calendar/"
          event = "BEGIN:VCALENDAR\\r\\nVERSION:2.0\\r\\nPRODID:test\\r\\nBEGIN:VEVENT\\r\\nUID:{uid}\\r\\nDTSTAMP:20260101T000000Z\\r\\nDTSTART:20260102T100000Z\\r\\nDTEND:20260102T110000Z\\r\\nSUMMARY:test\\r\\nEND:VEVENT\\r\\nEND:VCALENDAR\\r\\n"
          for user, uid in [(f"alice@${domain}:{alice}", "a1"), (f"slop@${domain}:{slop}", "s1")]:
              code = machine.succeed(
                  f"printf '{event.format(uid=uid)}' | curl -sS -o /dev/null -w '%{{http_code}}' -u {user} "
                  f"-X PUT -H 'Content-Type: text/calendar' --data-binary @- {cal}{uid}.ics")
              assert code == "201", code
          machine.succeed(f"curl -fsS -u slop@${domain}:{slop} {cal}a1.ics | grep -q UID:a1")
          # a token limited to calendar events
          cal_only = token("alice@${domain}", "hermes")
          machine.succeed(f"curl -fsS -u alice@${domain}:{cal_only} {cal}a1.ics | grep -q UID:a1")
          code = machine.succeed(
              f"printf '{event.format(uid='r1')}' | curl -sS -o /dev/null -w '%{{http_code}}' -u alice@${domain}:{cal_only} "
              f"-X PUT -H 'Content-Type: text/calendar' --data-binary @- {cal}r1.ics")
          assert code == "201", code
          machine.succeed(f"curl -fsS -u alice@${domain}:{cal_only} -X DELETE {cal}r1.ics")
          py(f"""
      import imaplib, ssl
      m = imaplib.IMAP4_SSL("127.0.0.1", 993, ssl_context=ssl._create_unverified_context())
      try:
          m.login("alice@${domain}", {cal_only!r})
      except imaplib.IMAP4.error:
          pass
      else:
          raise SystemExit("IMAP login with the calendar-only token worked")
      """)

      with subtest("folders: a new one with a copy, \\Archive is archive"):
          print(imap("alice@${domain}", alice, """
      print(m.create("foo"))
      m.select("INBOX")
      print(m.copy("1", "foo"))
      """))
          names = imap("alice@${domain}", alice, "print(m.list()[1])")
          for name in ["foo", "archive"]:
              assert f'"{name}"' in names or f" {name}" in names, (name, names)
          assert count("alice@${domain}", alice, "foo") == 1

      with subtest("bot: alice's mailboxes read-only + flags"):
          machine.succeed("systemctl restart stalwart-reconcile")
          out = imap("bot@${domain}", bot, """
      print(m.list()[1])
      box = '"Shared Folders/alice@${domain}/foo"'
      print(m.select(box))
      print(m.store("1", "+FLAGS", "\\\\Seen"))
      print(m.store("1", "+FLAGS", "\\\\Deleted"))
      print(m.expunge())
      """)
          print(out)
          assert "Shared Folders/alice@${domain}/foo" in out
          assert "('OK'" in out.split("\n")[2], out
          # it may flag \Deleted (IMAP right w), but not expunge (e)
          assert count("alice@${domain}", alice, "foo") == 1

      with subtest("no inbound throttles: 35 mails from one sender domain, a session each, within seconds"):
          before = count("alice@${domain}", alice)
          print(py("""
      import smtplib, time
      started = time.time()
      for i in range(35):
          with smtplib.SMTP("127.0.0.1", 25, local_hostname="coaxmetal") as s:
              # raises on any 4xx/5xx
              s.sendmail("news@lists.example.net", ["alice@${domain}"],
                  f"From: news@lists.example.net\\r\\nTo: alice@${domain}\\r\\nSubject: bulk {i}\\r\\n"
                  f"Message-ID: <bulk-{i}@lists.example.net>\\r\\n\\r\\nhello\\r\\n")
      print(f"35 accepted in {time.time() - started:.1f}s")
      """))
          retry(lambda _: count("alice@${domain}", alice) >= before + 35)
          assert count("alice@${domain}", alice) == before + 35

      with subtest("bulwark: login page, Stalwart reachable"):
          machine.wait_for_unit("bulwark.service")
          machine.wait_for_open_port(${toString nodes.machine.lass.servicePorts.bulwark})
          machine.wait_until_succeeds("curl -fsS ${bulwarkUrl}/api/health/ready", timeout=60)
          print(machine.succeed("curl -fsS ${bulwarkUrl}/api/health/ready"))
          login = machine.succeed("curl -fsS ${bulwarkUrl}/en/login")
          assert "<html" in login.lower(), login[:500]
          # the policy: All mail available, and on by default
          policy = json.loads(machine.succeed("curl -fsS ${bulwarkUrl}/api/admin/policy"))
          assert policy["features"]["crossAllViewEnabled"] is True, policy["features"]
          assert policy["defaults"] == {"enableUnifiedMailbox": True, "enableCrossAllView": True}, policy["defaults"]
    '';
}
