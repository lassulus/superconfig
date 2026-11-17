{
  config,
  lib,
  options,
  ...
}:
{
  secrets.store.vaultwarden = {
    files.vaultwarden_admin_token.deploy = false;
    files."vaultwarden.env" = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "vaultwarden";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.libargon2
            pkgs.pwgen
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            pwgen 20 1 | tr -d '\n' > "$out"/vaultwarden_admin_token
            argon2 "$(pwgen 20 1 | tr -d '\n')" -e < "$out"/vaultwarden_admin_token > vaultwarden_token_hashed
            cat > "$out/vaultwarden.env" << EOF
            ADMIN_TOKEN='$(cat vaultwarden_token_hashed)'
            EOF
          '';
        }
      );
  };
  lass.ports.${toString config.services.vaultwarden.config.ROCKET_PORT} = "vaultwarden";
  services.vaultwarden = {
    enable = true;
    environmentFile = config.secrets.store.vaultwarden.files."vaultwarden.env".path;
    config = options.services.vaultwarden.config.default // {
      SIGNUPS_ALLOWED = false;
      DOMAIN = "https://vault.lassul.us";
      WEBSOCKET_ENABLED = true;
    };
  };

  # StateDirectory before stateVersion 24.11
  lass.backup.state.vaultwarden.folders = [ "/var/lib/bitwarden_rs" ];

  services.nginx.virtualHosts."vault.lassul.us" = {
    enableACME = true;
    forceSSL = true;
    locations."/".proxyPass =
      "http://localhost:${toString config.services.vaultwarden.config.ROCKET_PORT}";
  };
}
