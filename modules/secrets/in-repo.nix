# The store backend "in_repo" for public files:
# vars/per-machine/<machine>/<secret>/<file>/value in the repo (in-repo.py),
# where clan's in_repo backend kept them. Readable at eval time via value,
# path is the file in the nix store, nothing is deployed.
{
  config,
  lib,
  ...
}:
let
  inherit (lib) mkOption types;
  cfg = config.secrets.settings.store.in_repo;
  inherit (config.secrets.settings) machine;
  prefix = "per-machine/${machine}";

  manifest = builtins.toFile "secrets-in-repo-${machine}.json" (builtins.toJSON { inherit prefix; });

  backend =
    op:
    { pkgs, ... }:
    lib.getExe (
      pkgs.writeShellApplication {
        name = "secrets-in-repo-${op}";
        runtimeInputs = [ pkgs.git ];
        text = ''
          exec ${pkgs.python3.interpreter} ${./in-repo.py} ${manifest} ${op} "$@"
        '';
      }
    );
in
{
  options.secrets.settings.store.in_repo.directory = mkOption {
    type = types.path;
    default = config.clan.core.settings.directory;
    description = "The repo, its vars/ dir holds the files.";
  };

  options.secrets.store = mkOption {
    type = types.attrsOf (
      types.submodule (secret: {
        options.files = mkOption {
          type = types.attrsOf (
            types.submodule (
              { config, ... }:
              let
                dir = "${prefix}/${secret.config.name}";
                rel = "${dir}/${config.name}";
                repoFile = "${cfg.directory}/vars/${rel}/value";
              in
              {
                options = {
                  value = mkOption {
                    type = types.str;
                    description = "Content of the file.";
                  };
                  exists = mkOption {
                    type = types.bool;
                    readOnly = true;
                    default = config.backend == "in_repo" && builtins.pathExists repoFile;
                    description = "Whether the file is in the repo yet.";
                  };
                };
                config = lib.mkIf (config.backend == "in_repo") {
                  deploy = false;
                  # same path as clan's in_repo backend
                  path = builtins.path {
                    name = lib.strings.sanitizeDerivationName "${dir}_${config.name}";
                    path = repoFile;
                  };
                  # like clan's in_repo: a missing file can be given a mkDefault
                  value =
                    if config.exists then
                      builtins.readFile repoFile
                    else
                      lib.mkOptionDefault (throw "${rel} is not generated yet, run deploy");
                };
              }
            )
          );
        };
      })
    );
  };

  config.secrets.backends.store.in_repo = {
    get = backend "get";
    set = backend "set";
    delete = backend "delete";
    list = backend "list";
  };
}
