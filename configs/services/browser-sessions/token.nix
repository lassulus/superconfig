# The token the gateway (proxy.nix) sends to the backends (host.nix).
# Shared (pass-shared), so the definition must be the same on every machine:
# both import this file.
{ lib, ... }:
{
  secrets.store.browser-sessions-backend = {
    backend = "pass-shared";
    files.token = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "browser-sessions-backend";
          runtimeInputs = [ pkgs.openssl ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            openssl rand -hex 32 > "$out"/token
          '';
        }
      );
  };
}
