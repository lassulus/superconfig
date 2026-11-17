# Tokens of the gateway's JSON API: Hermes' raw token (only read into its .env)
# and the `<name> <sha256>` tokens file for the gateway. Shared secret
# (pass-shared), so every importer (proxy.nix, coaxmetal's slopulus.nix) must
# define it equally.
{ lib, ... }:
{
  secrets.store.browser-sessions-api = {
    backend = "pass-shared";
    files.hermes-token.deploy = false;
    files.tokens = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "browser-sessions-api";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.openssl
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            openssl rand -hex 32 | tr -d '\n' > "$out/hermes-token"
            printf 'hermes %s\n' "$(sha256sum < "$out/hermes-token" | cut -d' ' -f1)" > "$out/tokens"
          '';
        }
      );
  };
}
