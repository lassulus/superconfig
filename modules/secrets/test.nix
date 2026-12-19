# The pass, pass-shared and in_repo backends against a fake password store
# (plain files in a git repo) and a repo: existing vars are kept, new public
# files are staged in the repo, deploy (local and over ssh, each pass
# backend to its own location) and the activation scripts install them
# root-only into one /run/secrets, a DynamicUser service reads
# one via LoadCredential, activation files are in place before activation.
# Prompts are answered with secrets-prompts for the answer backend.
{ self, pkgs }:
let
  inherit (self.packages.${pkgs.stdenv.hostPlatform.system}.nixos-secrets) jsonify;

  # passage stand-in: entry <name> is the plain file $PASSAGE_DIR/<name>.age
  fakePass = pkgs.writeShellScriptBin "pass" ''
    set -eu
    d=$PASSAGE_DIR
    g() { git -C "$d" -c user.name=t -c user.email=t@t "$@"; }
    cmd=$1
    shift
    while [ "''${1#-}" != "$1" ]; do shift; done
    case $cmd in
    show) echo "$1" >>/tmp/shows && cat "$d/$1.age" ;;
    insert) mkdir -p "$(dirname "$d/$1.age")" && cat >"$d/$1.age" && g add -A && g commit -q --allow-empty -m "insert $1" ;;
    rm) g rm -q "$1.age" && g commit -qm "rm $1" ;;
    git) g "$@" ;;
    esac
  '';

  # the public file clan generated before, as seen by the flake at eval time.
  # A source path, not a derivation: reading a build output at eval time
  # (IFD) fails on nixbot, eve's unsigned outputs can't be imported.
  repo = ./test-repo;

  # generators bring their own strict mode and PATH, the CLI's sandbox
  # clears the environment
  script =
    text:
    { pkgs, ... }:
    pkgs.lib.getExe (
      pkgs.writeShellApplication {
        name = "generate";
        runtimeInputs = [ pkgs.coreutils ];
        excludeShellChecks = [ "SC2154" ];
        inherit text;
      }
    );
in
pkgs.testers.runNixOSTest {
  name = "secrets-pass";
  node.specialArgs = { inherit self; };

  nodes.machine =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      json = jsonify {
        configuration = {
          _type = "configuration";
          inherit config pkgs;
        };
      };
      b = config.secrets.backends;
      # jsonify.nix runs a script given as a path (lib.getExe) through this
      # wrapper, which the CLI builds; the assertion below keeps the copy in sync
      wrapper =
        f:
        pkgs.writeScript "secrets-wrapper-script" ''
          #!/bin/sh
          exec ${f { inherit pkgs; }} "$@"
        '';
    in
    {
      imports = [ ./default.nix ];

      secrets.settings = {
        machine = "machine";
        store.in_repo.directory = repo;
      };
      secrets.store = {
        existing = {
          files.key = { };
          files."key.pub".backend = "in_repo";
          generate = script ''echo new >"$out"/key; echo new >"$out"/key.pub'';
        };
        common = {
          backend = "pass-shared";
          files.token = { };
          generate = script ''echo new >"$out"/token'';
        };
        shared-new = {
          backend = "pass-shared";
          files.token = { };
          generate = script ''echo generated-shared >"$out"/token'';
        };
        # a key pair whose public half goes into the repo
        pair = {
          files.key = { };
          files."key.pub".backend = "in_repo";
          generate = script ''echo private >"$out"/key; echo public >"$out"/key.pub'';
        };
        derived = {
          dependencies = [ "existing" ];
          files.rev = { };
          generate = script ''${pkgs.util-linux}/bin/rev <"$in"/existing/key >"$out"/rev'';
        };
        undeployed = {
          files.v = { };
          files.seed.deploy = false;
          generate = script ''echo generated >"$out"/v; echo seed >"$out"/seed'';
        };
        # ssh-keygen needs the CLI sandbox's /etc/passwd
        ssh-keygen = {
          files.user = { };
          files.key = { };
          generate =
            { pkgs, ... }:
            pkgs.lib.getExe (
              pkgs.writeShellApplication {
                name = "ssh-keygen";
                runtimeInputs = [
                  pkgs.coreutils
                  pkgs.openssh
                ];
                excludeShellChecks = [ "SC2154" ];
                text = ''
                  ssh-keygen -q -t ed25519 -N "" -f "$out"/key
                  rm "$out"/key.pub
                  head -c 8 /dev/urandom >/dev/null
                  id -un >"$out"/user
                '';
              }
            );
        };
        hash = {
          files.hash = { };
          generate = script ''${pkgs.mkpasswd}/bin/mkpasswd -m sha-512 pw >"$out"/hash'';
        };
        # read before activation, like boot.initrd.secrets
        early = {
          files.key.activation = true;
          generate = script ''echo early >"$out"/key'';
        };
        # prompts, answered beforehand with secrets-prompts
        asked = {
          prompts.key.description = "The key";
          files.key = { };
          generate = script ''cp "$prompts"/key "$out"/key'';
        };
        # depends on asked, so it comes after it; fails on the answer "fail"
        asked-multi = {
          dependencies = [ "asked" ];
          prompts.text.description = ''
            Some
            lines
          '';
          files.text = { };
          generate = script ''[ "$(cat "$prompts"/text)" != fail ]; cp "$prompts"/text "$out"/text'';
        };
      };
      environment.etc."early-path".text = config.secrets.store.early.files.key.path;

      users.mutableUsers = false;
      users.users.alice = {
        isNormalUser = true;
        hashedPasswordFile = config.secrets.store.hash.files.hash.path;
      };
      # started by a path unit on each change of watched/v
      secrets.store.watched = {
        files.v = { };
        generate = script ''head -c 16 /dev/urandom | od -An -tx1 >"$out"/v'';
      };
      systemd.paths.watched = {
        wantedBy = [ "multi-user.target" ];
        pathConfig.PathChanged = config.secrets.store.watched.files.v.path;
      };
      systemd.services.watched = {
        serviceConfig.Type = "oneshot";
        script = "echo >>/tmp/watched";
      };

      # a service not running as root gets a secret as credential
      systemd.services.svc = {
        serviceConfig = {
          Type = "oneshot";
          DynamicUser = true;
          LoadCredential = "rev:${config.secrets.store.derived.files.rev.path}";
        };
        script = ''
          cat ${config.secrets.store.derived.files.rev.path} && exit 1
          test "$(cat "$CREDENTIALS_DIRECTORY/rev")" = terces-dlo
        '';
      };
      environment.etc."key.pub".text = config.secrets.store.existing.files."key.pub".value;

      environment.systemPackages = [
        self.packages.${pkgs.stdenv.hostPlatform.system}.nixos-secrets
        self.packages.${pkgs.stdenv.hostPlatform.system}.secrets-prompts
        fakePass
        pkgs.git
        pkgs.bubblewrap
      ];
      environment.etc."secrets.json".text = builtins.toJSON json;
      # the CLI realises the scripts' .drv files, the VM cannot build them
      system.extraDependencies =
        assert
          lib.mapAttrs (_: s: (wrapper s.generate).drvPath) config.secrets.store
          == lib.mapAttrs (_: s: s.generate) json.store;
        map wrapper (
          [
            b.store.pass.get
            b.store.pass.set
            b.store.pass.list
            b.store.pass.delete
            b.store.pass.deploy.local
            b.store.pass.deploy.remote
            b.store.pass-shared.get
            b.store.pass-shared.set
            b.store.pass-shared.list
            b.store.pass-shared.delete
            b.store.pass-shared.deploy.local
            b.store.pass-shared.deploy.remote
            b.store.in_repo.get
            b.store.in_repo.set
            b.store.in_repo.list
            b.store.in_repo.delete
            b.prompt.answer.ask
            b.prompt.answer.fixup
          ]
          ++ map (s: s.generate) (builtins.attrValues config.secrets.store)
        );
      services.openssh.enable = true;
    };

  testScript = ''
    env = "export PASSAGE_DIR=/root/store SECRETS_REPO=/root/repo; "
    cli = env + "nixos-secrets {} --json /etc/secrets.json "
    sp = "secrets-prompts --flake /root/repo --json /etc/secrets.json machine "
    prompts = env + sp
    # no XDG_RUNTIME_DIR or TMPDIR here
    answers = "/tmp/secrets-prompts/machine"

    machine.wait_for_unit("multi-user.target")
    t.assertEqual("old-public", machine.succeed("cat /etc/key.pub"))

    # what clan left behind: secrets in the store, public files in the repo
    machine.succeed(
      "mkdir -p /root/repo && cp -r ${repo}/vars /root/repo && chmod -R u+w /root/repo",
      "git -C /root/repo init -q && git -C /root/repo add -A",
      "git init -q /root/store",
      env + "echo -n old-secret | pass insert -m clan-vars/per-machine/machine/existing/key",
      env + "echo -n shared-token | pass insert -m clan-vars/shared/common/token",
    )

    # the prompts generate would ask, without decrypting anything
    t.assertEqual(
      "machine asked/key  missing  The key\nmachine asked-multi/text  missing  Some lines\n",
      machine.succeed(prompts),
    )
    machine.fail(prompts + "asked/nope x", prompts + "nope/key x")
    machine.succeed(prompts + "asked/key 'v a l'")
    t.assertEqual(
      "machine asked/key  answered  The key\nmachine asked-multi/text  missing  Some lines\n",
      machine.succeed(prompts),
    )
    machine.succeed(env + "printf 'line 1\\nline 2\\n' | " + sp + "asked-multi/text")
    t.assertEqual(
      "machine asked/key  answered  The key\nmachine asked-multi/text  answered  Some lines\n",
      machine.succeed(prompts),
    )
    machine.succeed(
      f"test \"$(cat {answers}/asked/key)\" = 'v a l'",
      f"test \"$(stat -c %a {answers} {answers}/asked {answers}/asked/key)\" = '700\n700\n600'",
    )
    # a dry run runs no fixup (it names it), the answers stay
    t.assertIn("Running fixup for 'prompt/answer' (2 prompt(s))", machine.succeed(cli.format("generate --dry-run")))
    machine.succeed(f"test -e {answers}/asked/key", f"test -e {answers}/asked-multi/text")
    # the listing and the dry run decrypted nothing
    machine.succeed("test ! -e /tmp/shows")

    out = machine.succeed(cli.format("generate"))
    t.assertIn("Running fixup for 'prompt/answer' (2 prompt(s))", out)
    for name in ["existing", "common"]:
      t.assertIn(f"Skipping '{name}'", out)
    for name in ["derived", "undeployed", "hash", "ssh-keygen", "early", "pair", "shared-new", "asked", "asked-multi", "watched"]:
      t.assertIn(f"Updating '{name}'", out)
    t.assertEqual("v a l", machine.succeed(env + "pass show clan-vars/per-machine/machine/asked/key"))
    t.assertEqual("line 1\nline 2\n", machine.succeed(env + "pass show clan-vars/per-machine/machine/asked-multi/text"))
    # once generate succeeded, the answer backend's fixup removed the answers
    machine.succeed(f"test ! -e {answers}")
    t.assertEqual("", machine.succeed(prompts))
    machine.succeed(
      "test \"$(cat /root/repo/vars/per-machine/machine/pair/key.pub/value)\" = public",
      "git -C /root/repo diff --cached --name-only | grep -qx vars/per-machine/machine/pair/key.pub/value",
      "test ! -e /root/store/clan-vars/per-machine/machine/pair/key.pub.age",
      "test ! -e /root/repo/vars/per-machine/machine/pair/key",
    )
    t.assertEqual("private\n", machine.succeed(env + "pass show clan-vars/per-machine/machine/pair/key"))
    t.assertEqual("generated-shared\n", machine.succeed(env + "pass show clan-vars/shared/shared-new/token"))
    t.assertEqual("old-secret", machine.succeed(env + "pass show clan-vars/per-machine/machine/existing/key"))
    t.assertEqual("terces-dlo", machine.succeed(env + "pass show clan-vars/per-machine/machine/derived/rev"))
    t.assertIn("Successfully updated 0 secret(s)", machine.succeed(cli.format("generate")))

    machine.succeed(cli.format("deploy -l /"))
    # each pass backend has its own tarball with its own files
    machine.succeed(
      "tar -tzf /etc/secrets/secrets.tar.gz | grep -x per-machine/machine/existing/key",
      "! tar -tzf /etc/secrets/secrets.tar.gz | grep shared",
      "tar -tzf /etc/secrets-shared/secrets.tar.gz | grep -x shared/common/token",
      "! tar -tzf /etc/secrets-shared/secrets.tar.gz | grep per-machine",
    )
    # activation files are there right after deploy, before activation
    t.assertEqual("/etc/secrets/activation/per-machine/machine/early/key", machine.succeed("cat /etc/early-path"))
    machine.succeed(
      "test \"$(cat /etc/secrets/activation/per-machine/machine/early/key)\" = early",
      "test \"$(stat -c '%u:%g %a' /etc/secrets/activation/per-machine/machine/early/key)\" = '0:0 400'",
    )
    machine.succeed("/run/current-system/activate")
    machine.succeed(
      "test ! -e /run/secrets/per-machine/machine/early",
      "test \"$(cat /run/secrets/per-machine/machine/existing/key)\" = old-secret",
      "test \"$(cat /run/secrets/shared/common/token)\" = shared-token",
      "test \"$(cat /run/secrets/shared/shared-new/token)\" = generated-shared",
      "test \"$(findmnt -n -o FSTYPE /run/secrets)\" = tmpfs",
      "test ! -e /run/secrets/per-machine/machine/existing/key.pub",
      "test ! -e /run/secrets/per-machine/machine/undeployed/seed",
      "test \"$(find /run/secrets -type f -printf '%u:%g %m\\n' | sort -u)\" = 'root:root 400'",
      "test \"$(getent shadow alice | cut -d: -f2)\" = \"$(cat /run/secrets/per-machine/machine/hash/hash)\"",
      "passwd -S alice | grep -q ' P '",
      "systemctl start svc",
    )

    # over ssh: unchanged secrets are not decrypted again
    machine.succeed(
      "ssh-keygen -q -t ed25519 -N ''' -f /root/.ssh/id_ed25519",
      "cat /root/.ssh/id_ed25519.pub >>/root/.ssh/authorized_keys",
    )
    remote = "export SECRETS_TARGET=root@localhost SECRETS_SSH_OPTS='-o StrictHostKeyChecking=no'; " + cli.format("deploy")
    machine.succeed("rm /tmp/shows")
    machine.succeed(remote)
    machine.succeed("test ! -e /tmp/shows")
    machine.succeed(cli.format("generate -g hash"))
    machine.succeed("rm -f /tmp/shows")
    machine.succeed(remote)
    machine.succeed("grep -q hash/hash /tmp/shows")
    # reinstalled into the mounted /run/secrets, both backends' files again
    machine.succeed("/run/current-system/activate")
    machine.succeed(
      "test \"$(cat /run/secrets/shared/common/token)\" = shared-token",
      "test \"$(getent shadow alice | cut -d: -f2)\" = \"$(cat /run/secrets/per-machine/machine/hash/hash)\"",
      "test \"$(findmnt -n -o TARGET /run/secrets | wc -l)\" = 1",
    )

    # the same values again: no file is touched, the path unit stays quiet;
    # a file not in the tarball (a removed secret) disappears
    stat = "find /run/secrets -type f -printf '%P %i %Y %m %u\\n' | sort"
    # watched.path started before the first install mounted the tmpfs over
    # the dir it watched; on boot the activation mounts it before systemd runs
    machine.succeed("systemctl restart watched.path", "rm -f /tmp/watched")
    before = machine.succeed(stat)
    machine.succeed(
      "mkdir -p /run/secrets/per-machine/machine/removed",
      "echo x >/run/secrets/per-machine/machine/removed/f",
      "/run/current-system/activate",
    )
    machine.succeed(
      "test ! -e /run/secrets/per-machine/machine/removed",
      "test ! -e /run/secrets/.staging",
      "test \"$(stat -c %a /run/secrets)\" = 511",
    )
    t.assertEqual(before, machine.succeed(stat))
    machine.sleep(2)
    machine.succeed("test ! -e /tmp/watched")

    # a new watched/v is renamed into place, the path unit fires
    old = machine.succeed("cat /run/secrets/per-machine/machine/watched/v")
    machine.succeed(cli.format("generate -g watched"), remote, "/run/current-system/activate")
    t.assertNotEqual(old, machine.succeed("cat /run/secrets/per-machine/machine/watched/v"))
    machine.wait_until_succeeds("test -e /tmp/watched")
    machine.succeed(
      "test \"$(stat -c '%u:%g %a' /run/secrets/per-machine/machine/watched/v)\" = '0:0 400'",
      "test \"$(cat /run/secrets/shared/common/token)\" = shared-token",
    )

    # a generate failing after it read an answer keeps the answer, the next
    # successful one removes it
    machine.succeed(prompts + "asked-multi/text fail")
    machine.fail(cli.format("generate -g asked-multi"))
    t.assertEqual("fail", machine.succeed(f"cat {answers}/asked-multi/text"))
    t.assertEqual("line 1\nline 2\n", machine.succeed(env + "pass show clan-vars/per-machine/machine/asked-multi/text"))
    machine.succeed(prompts + "asked-multi/text ok", cli.format("generate -g asked-multi"), f"test ! -e {answers}")
    t.assertEqual("ok", machine.succeed(env + "pass show clan-vars/per-machine/machine/asked-multi/text"))

    # a prompt without an answer fails generate with the command to answer it
    out = machine.fail(cli.format("generate -g asked-multi") + "2>&1")
    t.assertIn(
      "no answer for machine asked-multi/text (Some lines): secrets-prompts machine asked-multi/text <value>"
      + "   (or pipe it: ... | secrets-prompts machine asked-multi/text)\n",
      out,
    )

    # the CLI's sandbox (flake.nix adds /dev, /proc and /tmp) runs
    # generators as the user running it, also a normal user; answers are
    # below $TMPDIR without XDG_RUNTIME_DIR
    t.assertEqual("root\n", machine.succeed(env + "pass show clan-vars/per-machine/machine/ssh-keygen/user"))
    alice = "su alice -c 'export XDG_RUNTIME_DIR= TMPDIR=/tmp/atmp PASSAGE_DIR=/tmp/astore SECRETS_REPO=/tmp/arepo; {}'"
    aprompts = "secrets-prompts --flake /tmp/arepo --json /etc/secrets.json machine "
    machine.succeed(
      "rm -f /tmp/shows && cp -r /root/repo /tmp/arepo && git init -q /tmp/astore && mkdir /tmp/atmp && chown -R alice /tmp/arepo /tmp/astore /tmp/atmp",
      alice.format(aprompts + "asked/key k && echo t | " + aprompts + "asked-multi/text"),
      "test -e /tmp/atmp/secrets-prompts/machine/asked/key",
      alice.format("nixos-secrets generate --json /etc/secrets.json"),
      "test ! -e /tmp/atmp/secrets-prompts/machine",
    )
    t.assertEqual("alice\n", machine.succeed("cat /tmp/astore/clan-vars/per-machine/machine/ssh-keygen/user.age"))
  '';
}
