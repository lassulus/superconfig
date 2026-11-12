# nixos-secrets with our backends: pass.nix stores secret files (pass
# per-machine, pass-shared shared between machines), in-repo.nix public
# files, answer.nix prompts (answered beforehand with secrets-prompts).
# secrets.store replaces clan.core.vars; the store backends keep clan's
# layout. No owner/group/mode: every secret is root:root 0400.
{
  self,
  config,
  options,
  lib,
  ...
}:
let
  inherit (lib) mkOption types;
in
{
  imports = [
    self.inputs.nixos-secrets.nixosModules.default
    ./pass.nix
    ./in-repo.nix
    ./answer.nix
  ];

  options.secrets.settings.machine = mkOption {
    type = types.str;
    default = config.clan.core.settings.machine.name;
    description = "Machine name in the store layout (per-machine/<machine>/...).";
  };

  config = {
    secrets.backends.defaults.store = "pass";
    secrets.backends.defaults.prompt = "answer";

    assertions = lib.optional (options ? clan.core.vars) {
      assertion = config.clan.core.vars.generators == { };
      message = "clan.core.vars.generators ${toString (lib.attrNames config.clan.core.vars.generators)}: clan vars are not deployed here, use secrets.store";
    };
  };
}
