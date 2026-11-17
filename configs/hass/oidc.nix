# Login via id.lassul.us (Zitadel project hass, configs/hass/proxy.nix) with
# the auth_oidc custom component, the only login (auth_providers below).
{
  config,
  lib,
  pkgs,
  ...
}:
{
  # Loaded from /config/packages like configs/hass/monitoring.nix.
  # automatic_user_linking: the first login reuses the HA user whose username
  # equals the preferred_username claim; only users granted the project can
  # log in at all.
  virtualisation.oci-containers.containers.homeassistant = {
    volumes = [
      "${pkgs.home-assistant-custom-components.auth_oidc}/custom_components/auth_oidc:/config/custom_components/auth_oidc:ro"
      "${pkgs.writeText "auth_oidc.yaml" ''
        auth_oidc:
          client_id: !env_var HASS_OIDC_CLIENT_ID
          discovery_url: https://id.lassul.us/.well-known/openid-configuration
          display_name: lassul.us ID
          features:
            automatic_user_linking: true
            include_groups_scope: false
      ''}:/config/packages/auth_oidc.yaml:ro"
      # No HA auth provider, so no username/password login. Packages can't set
      # it, configuration.yaml in the volume has once under homeassistant:
      #   auth_providers: !include auth_providers.yaml
      # Long-lived access tokens are not tied to a provider and keep working.
      "${pkgs.writeText "auth_providers.yaml" (builtins.toJSON [ ])}:/config/auth_providers.yaml:ro"
    ];
    environmentFiles = [ config.secrets.store.hass-oidc.files.env.path ];
  };

  secrets.store.hass-oidc = {
    files.env = { };
    prompts.client-id.description = "Client id of the Zitadel app hass/web (CLIENT_ID in /var/lib/zitadel-apps/hass-web.env on neoprism)";
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "hass-oidc";
          runtimeInputs = [
            pkgs.coreutils
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            printf 'HASS_OIDC_CLIENT_ID=%s\n' "$(cat "$prompts"/client-id)" > "$out/env"
          '';
        }
      );
  };
}
