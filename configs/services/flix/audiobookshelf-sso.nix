# Login to audiobookshelf (audible.lassul.us) via id.lassul.us (Zitadel
# project flix, configs/services/flix/proxy.nix), also from the apps.
# audiobookshelf keeps these settings in its database, so they are written
# there before every start; a first login creates the user.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  # the root-only secrets, credentials of audiobookshelf.service (below)
  credentials = "/run/credentials/audiobookshelf.service";
  db = "/var/lib/${config.services.audiobookshelf.dataDir}/config/absdatabase.sqlite";
  issuer = "https://id.lassul.us";
  # local stays for the root account, which only exists for the API
  settings = {
    authActiveAuthMethods = [
      "local"
      "openid"
    ];
    authOpenIDIssuerURL = issuer;
    authOpenIDAuthorizationURL = "${issuer}/oauth/v2/authorize";
    authOpenIDTokenURL = "${issuer}/oauth/v2/token";
    authOpenIDUserInfoURL = "${issuer}/oidc/v1/userinfo";
    authOpenIDJwksURL = "${issuer}/oauth/v2/keys";
    authOpenIDLogoutURL = "${issuer}/oidc/v1/end_session";
    authOpenIDTokenSigningAlgorithm = "RS256";
    authOpenIDButtonText = "Login with id.lassul.us";
    # the web ui goes straight to id.lassul.us; /login?autoLaunch=0 for root
    authOpenIDAutoLaunch = true;
    authOpenIDAutoRegister = true;
    # redirect uris under the web ui's base path, as in proxy.nix
    authOpenIDSubfolderForRedirectURLs = "/audiobookshelf";
    authOpenIDMobileRedirectURIs = [ "audiobookshelf://oauth" ];
  };
  sql = pkgs.writeText "audiobookshelf-sso.sql" ''
    UPDATE settings SET value = json_set(json_patch(value, json('${builtins.toJSON settings}')),
      '$.authOpenIDClientID', rtrim(readfile('${credentials}/audible-oidc-client-id'), char(10)),
      '$.authOpenIDClientSecret', rtrim(readfile('${credentials}/audible-oidc-client-secret'), char(10)))
    WHERE key = 'server-settings';
  '';
in
{
  secrets.store.audible-oidc = {
    files.client-id = { };
    files.client-secret = { };
    prompts.client-id.description = "Client id of the Zitadel app flix/audiobookshelf (CLIENT_ID in /var/lib/zitadel-apps/flix-audiobookshelf.env on neoprism)";
    prompts.client-secret.description = "Client secret of the Zitadel app flix/audiobookshelf (CLIENT_SECRET in the same file)";
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "audible-oidc";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            cat "$prompts"/client-id > "$out"/client-id
            cat "$prompts"/client-secret > "$out"/client-secret
          '';
        }
      );
  };
  systemd.services.audiobookshelf.serviceConfig.LoadCredential = [
    "audible-oidc-client-id:${config.secrets.store.audible-oidc.files.client-id.path}"
    "audible-oidc-client-secret:${config.secrets.store.audible-oidc.files.client-secret.path}"
  ];

  # The database only exists after the first start (setup page); from the
  # next start on the settings are applied.
  systemd.services.audiobookshelf.preStart = ''
    if [ -f ${db} ]; then
      ${lib.getExe pkgs.sqlite} ${db} < ${sql}
    fi
  '';
}
