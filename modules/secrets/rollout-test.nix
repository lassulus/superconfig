# Switching a machine from clan vars (clan-core's password-store backend) to
# modules/secrets and back, with real activations and reboots:
# - the machine runs the clan config (clan-core's modules) with what
#   `clan vars upload` left in /etc/secret-vars (clan-upload.py),
# - autoupgrade: it switches to the new config (specialisation "new", the
#   same secrets on secrets.store) with nothing deployed: the activation
#   fails without touching /run/secrets; booting it leaves no secrets,
# - deploy: nixos-secrets deploys to /etc/secrets(-shared), clan's upload
#   stays as it is,
# - rollback: the clan config gets its secrets from that upload.
# The secrets: a per-machine one read by a non-root service (clan: owner,
# new: LoadCredential), a shared one, a user's password hash (clan:
# neededFor = "users") and an activation secret.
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
    show) cat "$d/$1.age" ;;
    insert) mkdir -p "$(dirname "$d/$1.age")" && cat >"$d/$1.age" && g add -A && g commit -q --allow-empty -m "insert $1" ;;
    git) g "$@" ;;
    esac
  '';

  clanUpload = pkgs.writers.writePython3Bin "clan-upload" {
    flakeIgnore = [ "E501" ];
  } ./clan-upload.py;

  # the clan directory, no public files; a source path, not a derivation
  # (no IFD, see test.nix)
  repo = ./rollout-test-repo;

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

  # the same secrets on secrets.store, as the series ports them
  new =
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
      wrapper =
        f:
        pkgs.writeScript "secrets-wrapper-script" ''
          #!/bin/sh
          exec ${f { inherit pkgs; }} "$@"
        '';
      store = config.secrets.store;
    in
    {
      imports = [ ./default.nix ];
      rollout.new = true;

      secrets.store = {
        svc = {
          files.key = { };
          generate = script ''echo new >"$out"/key'';
        };
        common = {
          backend = "pass-shared";
          files.token = { };
          generate = script ''echo new >"$out"/token'';
        };
        password = {
          files.passwordHash = { };
          generate = script ''echo new >"$out"/passwordHash'';
        };
        early = {
          files.key.activation = true;
          generate = script ''echo new >"$out"/key'';
        };
      };
      users.users.alice.hashedPasswordFile = store.password.files.passwordHash.path;
      systemd.services.svc-reader = {
        serviceConfig = {
          Type = "oneshot";
          User = "svc";
          LoadCredential = "key:${store.svc.files.key.path}";
        };
        script = ''test "$(cat "$CREDENTIALS_DIRECTORY/key")" = svc-secret'';
      };
      environment.etc."early-path".text = store.early.files.key.path;

      environment.etc."secrets.json".text = builtins.toJSON json;
      environment.systemPackages = [ self.packages.${pkgs.stdenv.hostPlatform.system}.nixos-secrets ];
      # the CLI realises the scripts' .drv files, the VM cannot build them;
      # the assertion keeps the wrapper in sync with jsonify.nix's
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
          ]
          ++ map (s: s.generate) (builtins.attrValues config.secrets.store)
        );
    };
in
pkgs.testers.runNixOSTest {
  name = "secrets-rollout";
  node.specialArgs = { inherit self; };

  nodes.machine =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      gens = config.clan.core.vars.generators;
    in
    {
      imports = [ self.inputs.clan-core.nixosModules.clanCore ];

      options.rollout.new = lib.mkEnableOption "the config with modules/secrets";

      config = lib.mkMerge [
        {
          clan.core.settings.directory = repo;
          clan.core.settings.machine.name = "machine";
          # as flake.nix sets it for the clan
          clan.core.vars.settings.secretStore = "password-store";
          # as configs/default.nix
          clan.core.settings.state-version.enable = false;
          # switch-to-configuration installs no boot loader in the VM
          boot.loader.grub.enable = false;
          # the CLI realises scripts: room in the store for clan's nix min-free
          virtualisation.diskSize = 4096;
          virtualisation.writableStoreUseTmpfs = false;

          specialisation.new.configuration = new;

          users.mutableUsers = false;
          users.users.alice.isNormalUser = true;
          users.users.svc = {
            isSystemUser = true;
            group = "svc";
          };
          users.groups.svc = { };

          environment.systemPackages = [
            fakePass
            clanUpload
            pkgs.git
            pkgs.mkpasswd
          ];
        }

        # the clan config, as on master
        (lib.mkIf (!config.rollout.new) {
          clan.core.vars.generators = {
            svc = {
              files.key.owner = "svc";
              script = ''echo old >"$out"/key'';
            };
            common = {
              share = true;
              files.token = { };
              script = ''echo old >"$out"/token'';
            };
            password = {
              files.passwordHash.neededFor = "users";
              script = ''echo old >"$out"/passwordHash'';
            };
            early = {
              files.key.neededFor = "activation";
              script = ''echo old >"$out"/key'';
            };
          };
          users.users.alice.hashedPasswordFile = gens.password.files.passwordHash.path;
          systemd.services.svc-reader = {
            serviceConfig = {
              Type = "oneshot";
              User = "svc";
            };
            script = ''test "$(cat ${gens.svc.files.key.path})" = svc-secret'';
          };
          environment.etc."early-path".text = gens.early.files.key.path;

          # what clan-upload.py needs of the generators
          environment.etc."clan-generators.json".text = builtins.toJSON (
            lib.mapAttrsToList (name: g: {
              rel_dir = if g.share then "shared/${name}" else "per-machine/machine/${name}";
              files = lib.mapAttrsToList (_: f: {
                inherit (f)
                  name
                  deploy
                  secret
                  neededFor
                  mode
                  owner
                  group
                  ;
              }) g.files;
            }) gens
          );
        })
      ];
    };

  testScript =
    { nodes, ... }:
    let
      old = nodes.machine.system.build.toplevel;
      newConfig = nodes.machine.specialisation.new.configuration;
    in
    ''
      from test_driver.machine import QemuStartCommand

      old = "${old}"
      new = "${newConfig.system.build.toplevel}"
      old_vm = machine.start_command
      new_vm = QemuStartCommand("${newConfig.system.build.vm}/bin/run-machine-vm")
      env = "export PASSAGE_DIR=/root/store SECRETS_REPO=/root/repo; "
      svc_key = "/run/secrets/per-machine/machine/svc/key"
      token = "/run/secrets/shared/common/token"
      hash_path = "/run/secrets/per-machine/machine/password/passwordHash"
      user_hash_path = "/run/user-secrets/per-machine/machine/password/passwordHash"
      missing = "/etc/secrets/secrets.tar.gz is missing, /run/secrets is left as it is: run deploy"

      def switch(system, rc):
        got, out = machine.execute(f"{system}/bin/switch-to-configuration switch 2>&1")
        print(out)
        t.assertEqual(rc, got, out)
        return out

      def boot(vm):
        machine.shutdown()
        machine.start_command = vm
        machine.wait_for_unit("multi-user.target")
        # the boot's activation, in the initrd
        out = machine.succeed("journalctl -b -o cat -u initrd-nixos-activation.service")
        print(out)
        return out

      def secret(path, value, owner):
        machine.succeed(
          f"test \"$(cat {path})\" = '{value}'",
          f"test \"$(stat -c '%U:%G %a' {path})\" = '{owner}'",
        )

      def password(value):
        t.assertEqual(value, machine.succeed("getent shadow alice | cut -d: -f2").strip())

      def early(location):
        path = f"{location}/activation/per-machine/machine/early/key"
        t.assertEqual(path, machine.succeed("cat /etc/early-path"))
        t.assertEqual("early-key", machine.succeed(f"cat {path}"))

      # no staging tmpfs left behind (the installers leave an empty dir
      # after a first install)
      def no_staging():
        machine.succeed("! mountpoint -q /run/secrets.tmp", "! mountpoint -q /run/user-secrets.tmp")

      # the clan config with clan's upload: per-machine and shared secrets
      # with clan's owners, the user's hash in /run/user-secrets too
      def clan_works():
        secret(svc_key, "svc-secret", "svc:root 400")
        secret(token, "shared-token", "root:root 400")
        secret(hash_path, pw_hash, "root:root 400")
        secret(user_hash_path, pw_hash, "root:root 400")
        password(pw_hash)
        early("/etc/secret-vars")
        machine.succeed("systemctl start svc-reader")
        no_staging()

      # the new config after a deploy: everything root-only
      def new_works():
        secret(svc_key, "svc-secret", "root:root 400")
        secret(token, "shared-token", "root:root 400")
        secret(hash_path, pw_hash, "root:root 400")
        password(pw_hash)
        early("/etc/secrets")
        machine.succeed("systemctl start svc-reader")
        no_staging()

      # clan's upload, never touched by us
      def clan_upload():
        return machine.succeed("cd /etc/secret-vars && find . -type f -exec sha256sum {} + | sort")

      machine.wait_for_unit("multi-user.target")

      # what clan generated, in the password store
      machine.succeed(
        "git init -q /root/store",
        env + "echo -n svc-secret | pass insert -m clan-vars/per-machine/machine/svc/key",
        env + "echo -n shared-token | pass insert -m clan-vars/shared/common/token",
        env + "mkpasswd -m sha-512 pw | tr -d '\\n' | pass insert -m clan-vars/per-machine/machine/password/passwordHash",
        env + "echo -n early-key | pass insert -m clan-vars/per-machine/machine/early/key",
        "mkdir -p /root/repo/vars && git -C /root/repo init -q",
      )
      pw_hash = machine.succeed(env + "pass show clan-vars/per-machine/machine/password/passwordHash")

      # a clan deploy: upload, then switch
      machine.succeed(env + "clan-upload /etc/clan-generators.json /etc/secret-vars")
      upload = clan_upload()
      t.assertIn("./secrets_for_users.tar.gz", upload)
      switch(old, 0)
      clan_works()

      # autoupgrade, nothing deployed: setupSecrets fails before touching
      # anything, /run/secrets keeps clan's secrets, so the new config's
      # paths (/run/secrets, the same) and credentials still work; the
      # activation file is not there yet
      out = switch(new, 2)
      t.assertIn(missing, out)
      t.assertIn("Activation script snippet 'setupSecrets' failed (1)", out)
      t.assertIn("Failed to run activate script", out)
      secret(svc_key, "svc-secret", "svc:root 400")
      secret(token, "shared-token", "root:root 400")
      password(pw_hash)
      machine.succeed("systemctl start svc-reader", "test ! -e /etc/secrets")
      no_staging()

      # rolling back from there
      switch(old, 0)
      clan_works()

      # booting the new config with nothing deployed: no /run/secrets, the
      # user's password is locked, the credential is missing
      out = boot(new_vm)
      t.assertIn(missing, out)
      machine.succeed("test ! -e /run/secrets")
      password("!")
      machine.fail("systemctl start svc-reader")
      no_staging()

      # a nixos-secrets deploy, to /etc/secrets(-shared): the activation
      # installs both tarballs
      machine.succeed(env + "nixos-secrets deploy --json /etc/secrets.json -l /")
      machine.succeed("tar -tzf /etc/secrets-shared/secrets.tar.gz | grep -x shared/common/token")
      t.assertEqual(upload, clan_upload())
      switch(new, 0)
      new_works()

      # rollback after the deploy: clan's upload is still there
      switch(old, 0)
      clan_works()

      # and booting each
      boot(old_vm)
      clan_works()
      boot(new_vm)
      new_works()
      t.assertEqual(upload, clan_upload())
    '';
}
