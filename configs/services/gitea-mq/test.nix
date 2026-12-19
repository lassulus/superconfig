# ./default.nix next to ../gitea behind configs/nginx.nix, with a
# self-signed certificate for git.lassul.us: gitea-mq-gitea makes the bot
# user and its token (again after losing it or a revocation) and protects
# the default branch of a tagged repository gitea-mq administers, not of
# one without gitea-mq; the plain and the admin's forced merge are refused;
# a PR with auto-merge whose merge branch gitea-mq/<pr> gets green statuses
# is merged, one whose merge branch fails stays open with a comment. No
# nixbot: its statuses are posted by a user of that name.
{ pkgs, self }:
let
  certs = pkgs.runCommand "gitea-mq-test-certs" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=git.lassul.us \
      -addext "subjectAltName=DNS:git.lassul.us" \
      -keyout $out/key.pem -out $out/cert.pem
  '';
in
pkgs.testers.runNixOSTest {
  name = "gitea-mq";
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
      # modules/backup.nix and modules/secrets; only the values are used here
      options.lass.backup.state = lib.mkOption { type = lib.types.attrsOf lib.types.anything; };
      options.secrets.store = lib.mkOption { type = lib.types.attrsOf lib.types.anything; };
      config = {
        networking.hosts."127.0.0.1" = [ "git.lassul.us" ];
        security.pki.certificateFiles = [ "${certs}/cert.pem" ];
        services.nginx.virtualHosts."git.lassul.us" = {
          sslCertificate = "${certs}/cert.pem";
          sslCertificateKey = "${certs}/key.pem";
          enableACME = lib.mkForce false;
        };
        secrets.store.gitea-mq.files.webhook-secret.path = pkgs.writeText "webhook-secret" "test";
        environment.systemPackages = [ pkgs.jq ];
        virtualisation.memorySize = 2048;
      };
    };

  testScript =
    { nodes, ... }:
    let
      gitea = nodes.machine.services.gitea.package;
      preBackup = pkgs.writeShellScript "pre-backup" nodes.machine.lass.backup.state.gitea-mq.preBackup;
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

      # five starts in 10 s hit the start limit
      def reconcile():
          machine.succeed("systemctl reset-failed gitea-mq-gitea; systemctl start gitea-mq-gitea")

      def mq_token():
          return machine.succeed("cat /var/lib/gitea-mq-gitea/token").strip()

      def user(name, admin=False):
          flag = "--admin" if admin else ""
          cli(f"admin user create --username {name} --email {name}@example.org --random-password "
              f"--must-change-password=false {flag}")
          return cli(f"admin user generate-access-token --username {name} --token-name test --scopes all --raw").strip()

      def call(token, method, path, data=None):
          body = f"-d '{json.dumps(data)}' " if data is not None else ""
          out = machine.succeed(
              f"curl -sS -w '\\n%{{http_code}}' -X {method} -H 'Authorization: token {token}' "
              f"-H 'Content-Type: application/json' {body}https://git.lassul.us/api/v1{path}"
          )
          text, _, code = out.rpartition("\n")
          return int(code), (json.loads(text) if text.strip() else None)

      def ok(token, method, path, data=None):
          code, out = call(token, method, path, data)
          assert code < 300, (method, path, code, out)
          return out

      start_all()
      machine.wait_for_unit("gitea.service")
      machine.wait_for_unit("gitea-mq.service")
      machine.wait_until_succeeds("curl -fsS http://127.0.0.1:3011/healthz", timeout=60)

      with subtest("gitea-mq-gitea: bot user and token, replaced when lost or revoked"):
          token = mq_token()
          ok(token, "GET", "/repos/search?limit=1")
          scope = psql("select scope from access_token where name = 'gitea-mq'")
          assert sorted(scope.split(",")) == ["write:issue", "write:repository"], scope
          reconcile()
          assert mq_token() == token
          machine.succeed("rm /var/lib/gitea-mq-gitea/token")
          reconcile()
          assert mq_token() != token
          token = mq_token()
          psql("delete from access_token where name = 'gitea-mq'")
          reconcile()
          assert mq_token() != token
          ok(mq_token(), "GET", "/repos/search?limit=1")
          assert psql("select count(*) from access_token where name = 'gitea-mq'") == "1"
          machine.wait_until_succeeds("curl -fsS http://127.0.0.1:3011/healthz", timeout=60)

      lass = user("lass", admin=True)
      ci = user("nixbot")
      for repo in ["test", "other"]:
          ok(lass, "POST", "/user/repos", {"name": repo, "auto_init": True, "default_branch": "master"})
          ok(lass, "PUT", f"/repos/lass/{repo}/topics", {"topics": ["merge-queue", "build-with-buildbot"]})
          ok(lass, "PUT", f"/repos/lass/{repo}/collaborators/nixbot", {"permission": "write"})
      ok(lass, "PUT", "/repos/lass/test/collaborators/gitea-mq", {"permission": "admin"})

      with subtest("the default branch of a tagged repository gitea-mq administers is protected"):
          reconcile()
          rules = ok(lass, "GET", "/repos/lass/test/branch_protections")
          assert [(r["rule_name"], r["enable_push"], r["enable_force_push"], r["enable_status_check"],
                   r["status_check_contexts"], r["block_admin_merge_override"]) for r in rules] == [
              ("master", True, False, True, ["nixbot/nix-eval", "nixbot/nix-build", "gitea-mq"], True)
          ], rules
          assert ok(lass, "GET", "/repos/lass/other/branch_protections") == []
          # a changed required check is put back, the rest left alone
          ok(lass, "PATCH", "/repos/lass/test/branch_protections/master",
             {"status_check_contexts": ["x"], "required_approvals": 1})
          reconcile()
          rule = ok(lass, "GET", "/repos/lass/test/branch_protections/master")
          assert rule["status_check_contexts"] == ["nixbot/nix-eval", "nixbot/nix-build", "gitea-mq"], rule
          assert rule["required_approvals"] == 1, rule
          ok(lass, "PATCH", "/repos/lass/test/branch_protections/master", {"required_approvals": 0})

      with subtest("gitea-mq takes the repository on discovery and makes its webhook"):
          machine.systemctl("restart gitea-mq")
          machine.wait_until_succeeds(
              "curl -fsS http://127.0.0.1:3011/ | grep -q lass/test", timeout=60
          )
          hooks = ok(lass, "GET", "/repos/lass/test/hooks")
          assert [h["config"]["url"] for h in hooks] == ["http://127.0.0.1:3011/webhook/gitea"], hooks
          assert ok(lass, "GET", "/repos/lass/other/hooks") == []

      def content(name, **extra):
          return {"content": "dGVzdAo=", "message": name, **extra}

      # two PRs from master as it is now, then master moves on: a direct
      # push of lass's is still allowed, and no PR is up to date
      ok(lass, "POST", "/repos/lass/test/contents/one", content("one", new_branch="one"))
      ok(lass, "POST", "/repos/lass/test/contents/two", content("two", new_branch="two"))
      ok(lass, "POST", "/repos/lass/test/contents/master", content("master", branch="master"))
      prs = {
          name: ok(lass, "POST", "/repos/lass/test/pulls", {"title": name, "head": name, "base": "master"})
          for name in ["one", "two"]
      }

      def statuses(sha, nix_build="success"):
          for context, state in [("nixbot/nix-eval", "success"), ("nixbot/nix-build", nix_build)]:
              ok(ci, "POST", f"/repos/lass/test/statuses/{sha}", {"context": context, "state": state})

      def merge_branch(number):
          machine.wait_until_succeeds(
              f"curl -fsS https://git.lassul.us/api/v1/repos/lass/test/branches/gitea-mq/{number} "
              f"-H 'Authorization: token {lass}' | jq -e .commit.id",
              timeout=180,
          )
          return ok(lass, "GET", f"/repos/lass/test/branches/gitea-mq/{number}")["commit"]["id"]

      def pull(number):
          return ok(lass, "GET", f"/repos/lass/test/pulls/{number}")

      with subtest("no merge around the queue, also not by the admin"):
          one = prs["one"]
          statuses(one["head"]["sha"])
          for data in [{"Do": "merge"}, {"Do": "merge", "force_merge": True}]:
              code, out = call(lass, "POST", f"/repos/lass/test/pulls/{one['number']}/merge", data)
              assert code == 405, (data, code, out)
          assert not pull(one["number"])["merged"]

      with subtest("auto-merge: merged after the merge branch is green"):
          ok(lass, "POST", f"/repos/lass/test/pulls/{one['number']}/merge",
             {"Do": "merge", "merge_when_checks_succeed": True})
          sha = merge_branch(one["number"])
          commit = ok(lass, "GET", f"/repos/lass/test/git/commits/{sha}")
          assert one["head"]["sha"] in [p["sha"] for p in commit["parents"]], commit
          statuses(sha)
          retry(lambda _: pull(one["number"])["merged"], timeout_seconds=180)
          ok(lass, "GET", "/repos/lass/test/contents/one?ref=master")

      with subtest("auto-merge: a red merge branch leaves the PR open with a comment"):
          two = prs["two"]
          statuses(two["head"]["sha"])
          ok(lass, "POST", f"/repos/lass/test/pulls/{two['number']}/merge",
             {"Do": "merge", "merge_when_checks_succeed": True})
          statuses(merge_branch(two["number"]), nix_build="failure")

          def commented(_):
              comments = ok(lass, "GET", f"/repos/lass/test/issues/{two['number']}/comments")
              print(comments)
              return any(c["user"]["login"] == "gitea-mq" for c in comments)

          retry(commented, timeout_seconds=180)
          pr = pull(two["number"])
          assert not pr["merged"] and pr["state"] == "open", pr
          state = ok(lass, "GET", f"/repos/lass/test/commits/{two['head']['sha']}/status")
          assert {s["context"]: s["status"] for s in state["statuses"]}["gitea-mq"] == "failure", state

      with subtest("Gitea's webhook reaches gitea-mq on loopback"):
          delivered = psql(
              "select count(*) from hook_task t join webhook w on t.hook_id = w.id "
              "where w.url = 'http://127.0.0.1:3011/webhook/gitea' and t.is_delivered and t.is_succeed"
          )
          assert int(delivered) > 0, delivered

      with subtest("backup: a database dump"):
          machine.succeed("${preBackup}")
          machine.succeed("zcat /var/backup/postgresql/gitea-mq.sql.gz | grep -q 'CREATE TABLE'")
    '';
}
