{ lib, ... }:
{
  # Bearer token of slopulus-voice's API routes. Shared: coaxmetal
  # (configs/hermes-agent/bots/slopulus-voice.nix) checks it, neoprism
  # (configs/slopulus-proxy.nix) adds it to logged-in requests to
  # assist.lassul.us. Both machines import this file so the shared secret
  # definition stays identical. Read it out for clients on retiolum with
  #   pass show clan-vars/shared/hermes-voice/access-token
  secrets.store.hermes-voice = {
    backend = "pass-shared";
    files."access-token" = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "hermes-voice";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.openssl
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            openssl rand -hex 32 | tr -d '\n' > "$out/access-token"
          '';
        }
      );
  };
}
