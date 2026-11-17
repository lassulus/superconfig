# Login via id.lassul.us (Zitadel project flix, configs/services/flix/proxy.nix)
# with the SSO plugin, next to the normal Jellyfin passwords.
{
  self,
  config,
  lib,
  pkgs,
  ...
}:
let
  plugin = self.packages.${pkgs.stdenv.hostPlatform.system}.jellyfin-plugin-sso;
  pluginsDir = "${config.services.jellyfin.dataDir}/plugins";
  provider = "id.lassul.us";
  settings = pkgs.writeText "jellyfin-sso.json" (
    builtins.toJSON {
      inherit provider;
      pluginConfig = "${pluginsDir}/configurations/SSO-Auth.xml";
      brandingConfig = "${config.services.jellyfin.configDir}/branding.xml";
      # the root-only secret, a credential of jellyfin.service (below)
      clientIdFile = "/run/credentials/jellyfin.service/flix-oidc-client-id";
      # Public client with PKCE, so no OidSecret. The first login of an
      # unlinked identity takes over the account whose username equals the
      # preferred_username claim, else creates a new one.
      oid = {
        OidEndpoint = "https://${provider}";
        # Admin rights follow the Zitadel role `admin` of project flix
        # (proxy.nix), given in the console: each SSO login grants or
        # revokes Jellyfin's IsAdministrator. Library access stays open
        # to every user. Password logins are not touched.
        EnableAuthorization = true;
        RoleClaim = "urn:zitadel:iam:org:project:roles";
        AdminRoles = [ "admin" ];
        EnableAllFolders = true;
        # Jellyfin sees plain http from the proxy on neoprism.
        SchemeOverride = "https";
      };
      loginDisclaimer = ''
        <form action="https://flix.lassul.us/sso/OID/start/${provider}">
          <button class="raised block emby-button button-submit">Sign in with ${provider}</button>
        </form>
      '';
    }
  );
in
{
  assertions = [
    {
      assertion = lib.versions.major config.services.jellyfin.package.version == "12";
      message = "jellyfin-plugin-sso ${plugin.version} is built for Jellyfin 12, not ${config.services.jellyfin.package.version}";
    }
  ];

  secrets.store.flix-oidc = {
    files.client-id = { };
    prompts.client-id.description = "Client id of the Zitadel app flix/jellyfin (CLIENT_ID in /var/lib/zitadel-apps/flix-jellyfin.env on neoprism)";
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "flix-oidc";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            cat "$prompts"/client-id > "$out"/client-id
          '';
        }
      );
  };
  systemd.services.jellyfin.serviceConfig.LoadCredential = [
    "flix-oidc-client-id:${config.secrets.store.flix-oidc.files.client-id.path}"
  ];

  # Copied rather than linked: Jellyfin writes meta.json in the plugin dir.
  systemd.services.jellyfin.preStart = ''
    mkdir -p ${pluginsDir}
    rm -rf ${pluginsDir}/SSO-Auth_*
    cp -r --no-preserve=mode ${plugin} ${pluginsDir}/${plugin.pluginDir}
    ${pkgs.python3.interpreter} ${./jellyfin-sso-config.py} ${settings}
  '';
}
