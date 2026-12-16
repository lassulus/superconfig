# The store backends "pass" and "pass-shared": secret files are pass entries
# clan-vars/<prefix>/<secret>/<file> (pass.py), <prefix> is
# per-machine/<machine> for pass and shared for pass-shared, deployed and
# installed to /run/secrets/<prefix>/<secret> like clan's password-store did;
# activation files stay plain files below <location>/activation like its
# neededFor = "activation". The location is not clan's: what clan vars
# uploaded stays untouched, for rolling back to a clan generation. nix-darwin
# has no /run/secrets (no tmpfs installer), every file is an activation file
# there.
{
  self,
  config,
  options,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkOption types;
  cfg = config.secrets.settings.store.pass;
  inherit (config.secrets.settings) machine;

  allFiles = lib.concatMap (s: lib.attrValues s.files) (lib.attrValues config.secrets.store);

  # what deploy puts into <location>/secrets.tar.gz
  deployed = name: lib.filter (f: f.backend == name && f.deploy && !f.activation) allFiles;

  # The backend <name>: files below clan-vars/<prefix>, deployed to
  # <location> on the target. list finds the entries in the <list> dirs.
  passBackend =
    {
      name,
      prefix,
      location,
      list,
    }:
    let
      manifest = builtins.toFile "secrets-${name}-${machine}.json" (
        builtins.toJSON {
          inherit prefix location list;
          secrets = lib.mapAttrs (_: s: {
            inherit (s) dependencies;
            metadata = s.meta.backend == name;
            files = lib.mapAttrs (_: f: { inherit (f) activation; }) (
              lib.filterAttrs (_: f: f.backend == name) s.files
            );
          }) config.secrets.store;
        }
      );

      # pass comes from the caller's PATH (tools/deploy, devShell), with the
      # bulk key set up
      backend =
        op:
        { pkgs, ... }:
        lib.getExe (
          pkgs.writeShellApplication {
            name = "secrets-${name}-${op}";
            runtimeInputs = [
              pkgs.git
              pkgs.openssh
            ];
            text = ''
              exec ${pkgs.python3.interpreter} ${./pass.py} ${manifest} ${op} "$@"
            '';
          }
        );
    in
    {
      get = backend "get";
      set = backend "set";
      delete = backend "delete";
      list = backend "list";
      deploy.local = backend "deploy-local";
      deploy.remote = backend "deploy-remote";
    };

  # each backend deploys to its own location, it replaces it as a whole
  backends = {
    pass = {
      prefix = "per-machine/${machine}";
      location = cfg.secretLocation;
      # all of this machine's entries
      list = [ "per-machine/${machine}/*" ];
    };
    pass-shared = {
      prefix = "shared";
      location = "${cfg.secretLocation}-shared";
      # the shared secrets this machine uses, the others are other machines'
      list = lib.mapAttrsToList (name: _: "shared/${name}") (
        lib.filterAttrs (
          _: s: lib.any (f: f.backend == "pass-shared") (lib.attrValues s.files)
        ) config.secrets.store
      );
    };
  };

  tarballs = lib.mapAttrsToList (_: b: "${b.location}/secrets.tar.gz") (
    lib.filterAttrs (name: _: deployed name != [ ]) backends
  );

  # after clan-core's (nixosModules/clanCore/vars/secret/password-store.nix),
  # extracting several tarballs; a missing one (no deploy yet) changes nothing.
  # Installs file by file into the one tmpfs, so watchers of a file (path
  # units, inotify) see only its changes.
  installSecretTarball = pkgs.writeShellApplication {
    name = "install-secret-tarball";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.diffutils
      pkgs.findutils
      pkgs.gnutar
      pkgs.gzip
      pkgs.util-linux
    ];
    text = ''
      set -efu -o pipefail

      target=$1
      shift

      for src; do
        if [ ! -e "$src" ]; then
          echo "$src is missing, $target is left as it is: run deploy" >&2
          exit 1
        fi
      done

      echo "installing secrets from $* to $target" >&2

      extract() {
        local dir=$1
        shift
        for src; do
          tar -xf "$src" -C "$dir"
        done
      }

      mkdir -p "$target"
      if ! mountpoint -q "$target"; then
        mount -t tmpfs -o noswap tmpfs "$target"
        chmod 511 "$target"
      fi

      # on the same tmpfs, so that rename(2) moves a file into place atomically
      staging=$target/.staging
      rm -rf "$staging"
      mkdir -m 700 "$staging"
      extract "$staging" "$@"

      # gone from the tarball: removed
      mapfile -d "" old < <(find "$target" -mindepth 1 -path "$staging" -prune -o -printf '%P\0')
      for p in "''${old[@]}"; do
        if [ ! -e "$staging/$p" ] && [ ! -L "$staging/$p" ]; then
          rm -rf "''${target:?}/$p"
        fi
      done

      # new dirs, with the tarball's owner and mode
      mapfile -d "" dirs < <(find "$staging" -mindepth 1 -type d -printf '%P\0')
      for d in "''${dirs[@]}"; do
        if [ -L "$target/$d" ] || [ ! -d "$target/$d" ]; then
          rm -rf "''${target:?}/$d"
          mkdir "$target/$d"
        fi
        chown --reference="$staging/$d" "$target/$d"
        chmod --reference="$staging/$d" "$target/$d"
      done

      # new or changed files are renamed into place, unchanged ones keep
      # their inode and mtime
      mapfile -d "" files < <(find "$staging" -mindepth 1 ! -type d -printf '%P\0')
      for f in "''${files[@]}"; do
        if [ -d "$target/$f" ] && [ ! -L "$target/$f" ]; then
          rm -rf "''${target:?}/$f"
        fi
        if [ -L "$staging/$f" ] || [ -L "$target/$f" ] ||
          [ "$(stat -c '%a %u %g' "$staging/$f")" != "$(stat -c '%a %u %g' "$target/$f" 2>/dev/null)" ] ||
          ! cmp -s "$staging/$f" "$target/$f"; then
          mv -fT "$staging/$f" "$target/$f"
        fi
      done

      rm -rf "$staging"
    '';
  };
in
{
  # clan's password-store module would install /run/secrets as well
  disabledModules = [
    "${self.inputs.clan-core}/nixosModules/clanCore/vars/secret/password-store.nix"
  ];

  options.secrets.settings.store.pass.secretLocation = mkOption {
    type = types.str;
    # not clan's /etc/secret-vars, which is kept for rollbacks
    default = "/etc/secrets";
    description = "Where deploy puts pass's tarball and activation secrets on the target, pass-shared's go to <secretLocation>-shared.";
  };

  options.secrets.store = mkOption {
    type = types.attrsOf (
      types.submodule (secret: {
        options.files = mkOption {
          type = types.attrsOf (
            types.submodule (
              { config, ... }:
              let
                b = backends.${config.backend};
                rel = "${b.prefix}/${secret.config.name}/${config.name}";
              in
              {
                options.activation = mkOption {
                  type = types.bool;
                  # nix-darwin: no /run/secrets
                  default = !(options ? systemd.tmpfiles);
                  description = ''
                    Deploy as a plain file below the backend's location/activation
                    instead of /run/secrets (clan's neededFor = "activation"):
                    it is there once deploy uploaded it, before
                    switch-to-configuration, whose bootloader install (copying
                    boot.initrd.secrets) runs before the activation installs
                    /run/secrets.
                  '';
                };
                # same paths as clan's password-store backend
                config.path = lib.mkIf (backends ? ${config.backend}) (
                  if config.activation then "${b.location}/activation/${rel}" else "/run/secrets/${rel}"
                );
              }
            )
          );
        };
      })
    );
  };

  config = {
    secrets.backends.store = lib.mapAttrs (name: b: passBackend (b // { inherit name; })) backends;

    # installs what deploy uploaded before users (password hashes), all
    # root:root 0400; services that don't run as root use LoadCredential.
    # A changed file is replaced, not rewritten: a path unit watching it
    # needs PathChanged= (IN_MOVED_TO), not PathModified= alone.
    system.activationScripts = lib.mkIf (tarballs != [ ]) {
      setupSecrets = lib.stringAfter [ "specialfs" ] ''
        [ -e /run/current-system ] || echo setting up secrets...
        ${installSecretTarball}/bin/install-secret-tarball /run/secrets ${toString tarballs}
      '';
      users.deps = [ "setupSecrets" ];
    };
    assertions = lib.optional (options ? systemd.sysusers) {
      # clan's systemd variant of the installer is not copied
      assertion = !config.systemd.sysusers.enable && !config.services.userborn.enable;
      message = "modules/secrets installs secrets with activation scripts, which sysusers/userborn do not run before users";
    };
  };
}
