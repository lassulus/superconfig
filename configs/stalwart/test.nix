# configs/stalwart/server.nix and ./webmail.nix with test data and a stub of
# Zitadel (discovery, introspection): the plan applied before the start and
# again without changes, app passwords created once into token files and
# used for IMAP, SMTP and CalDAV, bearer tokens via introspection, relay
# from localhost, catch-all, copies, a list with an outside member (envelope
# sender rewritten), DKIM signing, the mailbox and calendar shares,
# Bulwark serving its login page with Stalwart reachable, and the outside
# mailboxes (./outside-mailboxes.nix) against a provider (Postfix and
# Dovecot): two-way sync, sending as them through the provider, mail to
# them through its MX.
{
  pkgs,
  stalwart,
  bulwark,
}:
let
  domain = "example.org";
  issuer = "http://127.0.0.1:9000";
  tokenDir = "/var/lib/stalwart-tokens";
  # the provider: MX of the outside domain, IMAP and submission
  outsideDomain = "provider.example.net";
  providerHost = "mx.${outsideDomain}";
  # the addresses only in the files, as the answers to the prompts on
  # neoprism; <local>@provider.example.net is the tree
  # provider.example/<local>/ (the domain without its TLD)
  boxes = {
    mailbox1 = "box1@${outsideDomain}";
    mailbox2 = "box2@${outsideDomain}";
  };
  outsideMailboxes = {
    account = "alice@${domain}";
    mailboxes = lib.mapAttrs (key: _: {
      host = providerHost;
      imapPort = 993;
      smtpPort = 465;
      addressFile = "${secrets}/${key}-address";
      passwordFile = "${secrets}/${key}-password";
    }) boxes;
  };
  mbsyncPermissions = [
    "authenticate"
    "imapAuthenticate"
    "imapCapability"
    "imapEnable"
    "imapNamespace"
    "imapList"
    "imapSelect"
    "imapFetch"
    "imapStore"
    "imapAppend"
    "imapExpunge"
    "imapCreate"
  ];
  inherit (pkgs) lib;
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
        # not a CA: mbsync trusts it as it is (./outside-mailboxes.nix)
        openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=mail.${domain} \
          -addext basicConstraints=critical,CA:FALSE \
          -keyout $out/tls-key -out $out/tls-cert
        openssl genrsa -out $out/dkim 2048
        # the provider's certificate, from a CA the Stalwart host trusts
        openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=test-ca \
          -addext keyUsage=critical,keyCertSign,cRLSign \
          -keyout ca-key -out $out/ca-cert
        openssl req -newkey rsa:2048 -nodes -subj /CN=${providerHost} \
          -keyout $out/provider-key -out provider.csr
        cat > ext <<EOF
        subjectAltName=DNS:${providerHost}
        basicConstraints=critical,CA:FALSE
        keyUsage=critical,digitalSignature,keyEncipherment
        extendedKeyUsage=serverAuth
        subjectKeyIdentifier=hash
        authorityKeyIdentifier=keyid
        EOF
        openssl x509 -req -in provider.csr -CA $out/ca-cert -CAkey ca-key -CAcreateserial \
          -days 3650 -extfile ext -out $out/provider-cert
        ${lib.concatMapStrings (key: ''
          echo '${boxes.${key}}' > $out/${key}-address
          printf '${key}-pw' > $out/${key}-password
          echo '${boxes.${key}}:{PLAIN}${key}-pw:5000:5000::/var/vmail/${boxes.${key}}' >> $out/dovecot-users
        '') (lib.attrNames boxes)}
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
  nodes.provider =
    { ... }:
    {
      networking.firewall.allowedTCPPorts = [
        25
        465
        993
      ];
      users.users.vmail = {
        uid = 5000;
        group = "vmail";
        isSystemUser = true;
      };
      users.groups.vmail.gid = 5000;
      systemd.tmpfiles.rules = [ "d /var/vmail 0700 vmail vmail -" ];
      services.dovecot2 = {
        enable = true;
        package = pkgs.dovecot;
        settings = {
          dovecot_config_version = pkgs.dovecot.version;
          dovecot_storage_version = pkgs.dovecot.version;
          protocols = [
            "imap"
            "lmtp"
          ];
          mail_driver = "maildir";
          mail_path = "~/Maildir";
          ssl = "required";
          ssl_server_cert_file = "${secrets}/provider-cert";
          ssl_server_key_file = "${secrets}/provider-key";
          "passdb passwd-file".passwd_file_path = "${secrets}/dovecot-users";
          "userdb passwd-file".passwd_file_path = "${secrets}/dovecot-users";
          "namespace inbox" = {
            inbox = true;
            separator = "/";
            "mailbox Sent" = {
              special_use = "\\Sent";
              auto = "subscribe";
            };
            "mailbox Trash" = {
              special_use = "\\Trash";
              auto = "subscribe";
            };
          };
          "service lmtp"."unix_listener /var/lib/postfix/queue/private/dovecot-lmtp" = {
            user = "postfix";
            group = "postfix";
            mode = "0600";
          };
          "service auth"."unix_listener /var/lib/postfix/queue/private/auth" = {
            user = "postfix";
            group = "postfix";
            mode = "0600";
          };
        };
      };
      systemd.services.dovecot = {
        after = [ "postfix-setup.service" ];
        wants = [ "postfix-setup.service" ];
      };
      services.postfix = {
        enable = true;
        enableSubmissions = true;
        settings.main = {
          myhostname = providerHost;
          virtual_mailbox_domains = [ outsideDomain ];
          virtual_transport = "lmtp:unix:private/dovecot-lmtp";
          smtpd_tls_chain_files = [
            "${secrets}/provider-key"
            "${secrets}/provider-cert"
          ];
          smtpd_tls_security_level = "may";
          smtpd_sasl_type = "dovecot";
          smtpd_sasl_path = "private/auth";
          # a mailbox sends only as itself, as at the real provider
          smtpd_sender_login_maps = "pcre:${pkgs.writeText "logins" "/^(.*)$/ \${1}\n"}";
        };
        submissionsOptions = {
          smtpd_sasl_auth_enable = "yes";
          smtpd_client_restrictions = "permit_sasl_authenticated,reject";
          smtpd_sender_restrictions = "reject_sender_login_mismatch";
          smtpd_relay_restrictions = "permit_sasl_authenticated,reject";
        };
      };
      environment.systemPackages = [ pkgs.python3 ];
    };
  nodes.machine =
    { config, nodes, ... }:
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
          inherit outsideMailboxes;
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
            {
              account = outsideMailboxes.account;
              client = "mbsync";
              permissions = mbsyncPermissions;
            }
          ];
        })
        (import ./outside-mailboxes.nix {
          inherit outsideMailboxes;
          tokenFile = "${tokenDir}/${outsideMailboxes.account}-mbsync";
          certFile = "${secrets}/tls-cert";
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
      # the provider's certificate, for mbsync and Stalwart
      security.pki.certificateFiles = [ "${secrets}/ca-cert" ];
      # DNS of the outside domain (MX and the provider's name) instead of
      # the resolver of ./server.nix
      services.kresd.enable = lib.mkForce false;
      services.unbound = {
        enable = true;
        settings.server = {
          local-zone = [ "\"${outsideDomain}.\" static" ];
          local-data = [
            "\"${outsideDomain}. IN MX 10 ${providerHost}.\""
            "\"${providerHost}. IN A ${nodes.provider.networking.primaryIPAddress}\""
          ];
        };
      };
      # the test syncs when it wants to
      systemd.timers.outside-mailboxes.enable = false;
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

      start_all()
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

      box1, box2 = "${boxes.mailbox1}", "${boxes.mailbox2}"
      box_pw = {box1: "mailbox1-pw", box2: "mailbox2-pw"}

      def at_provider(box, code):
          # from the Stalwart host, as mbsync: the provider's name, its certificate verified
          return py(f"""
      import imaplib, ssl
      m = imaplib.IMAP4_SSL("${providerHost}", 993, ssl_context=ssl.create_default_context())
      m.login({box!r}, {box_pw[box]!r})
      {code}
      """)

      def deliver_at_provider(rcpt, subject):
          provider.succeed(f"""python3 - <<'EOF'
      import smtplib
      with smtplib.SMTP("127.0.0.1", 25) as s:
          s.sendmail("someone@example.net", [{rcpt!r}],
              "From: someone@example.net\\r\\nTo: {rcpt}\\r\\nSubject: {subject}\\r\\n\\r\\nhello\\r\\n")
      EOF""")

      # FLAGS of the message with this subject in the mailbox, "" if there is none
      def flags_code(mailbox, subject):
          return f"""
      m.select({mailbox!r}, readonly=True)
      ids = m.search(None, "SUBJECT", {json.dumps(subject)!r})[1][0].split()
      print(m.fetch(ids[0], "(FLAGS)")[1][0].decode() if ids else "")
      """

      def set_flags_code(mailbox, subject, op, flags, expunge=False):
          return f"""
      m.select({mailbox!r})
      ids = m.search(None, "SUBJECT", {json.dumps(subject)!r})[1][0].split()
      assert len(ids) == 1, ids
      assert m.store(ids[0], {op!r}, {flags!r})[0] == "OK"
      if {expunge!r}:
          assert m.expunge()[0] == "OK"
      """

      def outside_count(box, mailbox="INBOX"):
          return int(at_provider(box, f"print(m.select({mailbox!r}, readonly=True)[1][0].decode())"))

      def sync():
          machine.succeed("systemctl start outside-mailboxes.service || "
              "{ journalctl -u outside-mailboxes --no-pager | tail -n 60; false; }")

      def jmap(user, password, calls):
          return json.loads(py(f"""
      import base64, json, urllib.request
      req = urllib.request.Request("${http}/jmap/", data=json.dumps({{
          "using": ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail", "urn:ietf:params:jmap:submission"],
          "methodCalls": {calls!r}}}).encode(), headers={{
          "Content-Type": "application/json",
          "Authorization": "Basic " + base64.b64encode(f"{user}:{password}".encode()).decode()}})
      print(json.dumps(json.load(urllib.request.urlopen(req))["methodResponses"]))
      """))

      provider.wait_for_unit("postfix.service")
      provider.wait_for_unit("dovecot.service")
      provider.wait_for_open_port(465)
      provider.wait_for_open_port(993)

      with subtest("outside: the provider's mail and folders in alice's <domain without TLD>/<local>/"):
          for subject in ["mail 1", "mail 2", "mail 3"]:
              deliver_at_provider(box1, subject)
          retry(lambda _: outside_count(box1) == 3)
          sync()
          assert count("alice@${domain}", alice, "provider.example/box1/INBOX") == 3
          names = imap("alice@${domain}", alice, "print(m.list()[1])")
          for name in ["provider.example/box1/Sent", "provider.example/box1/Trash", "provider.example/box2/INBOX"]:
              assert name in names, (name, names)
          # a new folder in Stalwart reaches the provider
          imap("alice@${domain}", alice, """
      assert m.create("provider.example/box1/Projekt")[0] == "OK"
      assert m.append("provider.example/box1/Projekt", None, None,
          b"From: alice@${domain}\\r\\nSubject: projekt\\r\\n\\r\\nhello\\r\\n")[0] == "OK"
      """)
          sync()
          assert outside_count(box1, "Projekt") == 1
          # a second run changes nothing
          sync()
          assert count("alice@${domain}", alice, "provider.example/box1/INBOX") == 3
          assert outside_count(box1) == 3

      with subtest("outside: flags both ways"):
          imap("alice@${domain}", alice, set_flags_code("provider.example/box1/INBOX", "mail 1", "+FLAGS", "(\\Seen \\Flagged)"))
          at_provider(box1, set_flags_code("INBOX", "mail 2", "+FLAGS", "(\\Seen \\Answered)"))
          sync()
          there = at_provider(box1, flags_code("INBOX", "mail 1"))
          assert "\\Seen" in there and "\\Flagged" in there, there
          here = imap("alice@${domain}", alice, flags_code("provider.example/box1/INBOX", "mail 2"))
          assert "\\Seen" in here and "\\Answered" in here, here
          # and taken away again
          at_provider(box1, set_flags_code("INBOX", "mail 1", "-FLAGS", "(\\Flagged)"))
          sync()
          here = imap("alice@${domain}", alice, flags_code("provider.example/box1/INBOX", "mail 1"))
          assert "\\Seen" in here and "\\Flagged" not in here, here

      with subtest("outside: delete and expunge both ways"):
          imap("alice@${domain}", alice, set_flags_code("provider.example/box1/INBOX", "mail 1", "+FLAGS", "(\\Deleted)", expunge=True))
          at_provider(box1, set_flags_code("INBOX", "mail 2", "+FLAGS", "(\\Deleted)", expunge=True))
          sync()
          assert at_provider(box1, flags_code("INBOX", "mail 1")) == ""
          assert imap("alice@${domain}", alice, flags_code("provider.example/box1/INBOX", "mail 2")) == ""
          assert outside_count(box1) == 1
          assert count("alice@${domain}", alice, "provider.example/box1/INBOX") == 1

      with subtest("outside: alice sends as box1 (as Bulwark does) through the provider, logged in as box1"):
          session = json.loads(machine.succeed(f"curl -fsS -u alice@${domain}:{alice} ${http}/jmap/session"))
          account = session["primaryAccounts"]["urn:ietf:params:jmap:mail"]
          [[_, identities, _], [_, mailboxes, _]] = jmap("alice@${domain}", alice, [
              ["Identity/get", {"accountId": account}, "0"],
              ["Mailbox/get", {"accountId": account, "properties": ["id", "role", "name"]}, "1"]])
          print(identities)
          identity = next(i["id"] for i in identities["list"] if i["email"] == box1)
          role = {m["role"]: m["id"] for m in mailboxes["list"] if m.get("role")}
          res = jmap("alice@${domain}", alice, [
              ["Email/set", {"accountId": account, "create": {"e": {
                  "mailboxIds": {role["drafts"]: True}, "keywords": {"$seen": True, "$draft": True},
                  "from": [{"email": box1}], "to": [{"email": box2}], "subject": "from box1",
                  "bodyValues": {"1": {"value": "hello"}}, "textBody": [{"partId": "1", "type": "text/plain"}]}}}, "0"],
              ["EmailSubmission/set", {"accountId": account,
                  "create": {"s": {"emailId": "#e", "identityId": identity}},
                  "onSuccessUpdateEmail": {"#s": {"mailboxIds": {role["sent"]: True}, "keywords/$draft": None}}}, "1"]])
          print(res)
          assert "s" in res[1][1].get("created", {}), res
          retry(lambda _: outside_count(box2) == 1)
          logins = provider.succeed("journalctl --no-pager | grep sasl_username")
          print(logins)
          assert f"sasl_username={box1}" in logins, logins
          # box2 at the provider has it, and so has alice's copy of box2
          sync()
          assert imap("alice@${domain}", alice, flags_code("provider.example/box2/INBOX", "from box1")) != ""
          # Bulwark's sent copy is in alice's Sent (the account's one mailbox
          # with role sent); moved into box1's Sent, it reaches the provider's
          imap("alice@${domain}", alice, """
      m.select("Sent")
      ids = m.search(None, "SUBJECT", '"from box1"')[1][0].split()
      assert len(ids) == 1, ids
      assert m.copy(ids[0], "provider.example/box1/Sent")[0] == "OK"
      """)
          sync()
          assert outside_count(box1, "Sent") == 1

      with subtest("outside: alice's mail to box1 goes to the provider's MX, not into her mailbox"):
          # another address of the domain, unknown to Stalwart: taken, and to the MX too
          smtp(465, "alice@${domain}", ["other@${outsideDomain}"], "to other", ("alice@${domain}", alice))
          retry(lambda _: "to=<other@${outsideDomain}>" in provider.succeed("journalctl --no-pager | grep postfix"))
          smtp(465, "alice@${domain}", [box1], "to box1", ("alice@${domain}", alice))
          retry(lambda _: at_provider(box1, flags_code("INBOX", "to box1")) != "")
          assert "from=<alice@${domain}>" in provider.succeed("journalctl --no-pager | grep 'postfix/qmgr'")
          assert imap("alice@${domain}", alice, flags_code("INBOX", "to box1")) == ""

      with subtest("outside: mbsync's token does IMAP sync only"):
          mbsync = token("alice@${domain}", "mbsync")
          assert "provider.example/box1/Projekt" in imap("alice@${domain}", mbsync, "print(m.list()[1])")
          # Stalwart hangs up on a command the token may not do
          for command in ['m.delete("provider.example/box1/Projekt")', 'm.rename("provider.example/box1/Projekt", "elsewhere")',
                          'm.select("INBOX"); m.copy("1", "Trash")']:
              imap("alice@${domain}", mbsync, f"""
      try:
          res = {command}
      except imaplib.IMAP4.abort:
          pass
      else:
          raise SystemExit(f"done with the mbsync token: {{res}}")
      """)
          assert count("alice@${domain}", alice, "provider.example/box1/Projekt") == 1
          out = machine.succeed(f"curl -sS -u alice@${domain}:{mbsync} -H 'Content-Type: application/json' "
              "-d '{\"using\":[\"urn:ietf:params:jmap:core\",\"urn:ietf:params:jmap:mail\"],"
              "\"methodCalls\":[[\"Mailbox/get\",{},\"0\"]]}' ${http}/jmap/")
          print(out)
          assert '"list"' not in out, out
          py(f"""
      import smtplib, ssl
      s = smtplib.SMTP_SSL("127.0.0.1", 465, context=ssl._create_unverified_context())
      try:
          s.login("alice@${domain}", {mbsync!r})
      except smtplib.SMTPAuthenticationError:
          pass
      else:
          raise SystemExit("SMTP login with the mbsync token worked")
      """)

      with subtest("outside: addresses only in the credential files, said once"):
          # the units, the plan and the scripts that use them
          paths = machine.succeed(
              "nix-store -qR /etc/systemd/system/stalwart.service /etc/systemd/system/outside-mailboxes.service"
              " | grep -E 'stalwart-plan|stalwart-apply|outside-mailboxes|unit-' | grep -v test-secrets"
          ).split()
          assert any("stalwart-plan" in p for p in paths) and any(p.endswith("-outside-mailboxes") for p in paths), paths
          machine.fail(f"grep -rl box1@ {' '.join(paths)}")
          # Stalwart was restarted, mbsync ran many times: each says
          # the mailboxes once
          said = machine.succeed("journalctl -u stalwart --no-pager | grep -c 'outside mailboxes now:'").strip()
          assert said == "1", said
          machine.succeed("journalctl -u stalwart --no-pager | grep -q 'mailbox1: box1@${outsideDomain}'")
          said = machine.succeed("journalctl -u outside-mailboxes --no-pager | grep -c 'new mbsync config:'").strip()
          assert said == "1", said
          machine.succeed("journalctl -u outside-mailboxes --no-pager | grep -q 'Near :stalwart:provider.example/box1/INBOX'")
    '';
}
