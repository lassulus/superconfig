{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.lass.zitadel;
  zitadel = config.services.zitadel;
  appsDir = "/var/lib/zitadel-apps";
  # Written by zitadel's setup when it creates the first instance.
  patFile = "/var/lib/zitadel/reconcile.pat";

  # Android signs passkey assertions from an app with the origin
  # android:apk-key-hash:<base64url(sha256 of the signing cert)>, not the
  # instance's https origin. Colon hex fingerprint -> that origin.
  androidOrigin =
    fingerprint:
    let
      hex = lib.replaceStrings [ ":" ] [ "" ] fingerprint;
      bytes = lib.genList (i: lib.fromHexString (builtins.substring (i * 2) 2 hex)) (
        builtins.stringLength hex / 2
      );
      alphabet = lib.stringToCharacters "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
      group =
        i:
        let
          g = lib.sublist (i * 3) 3 bytes;
          v = builtins.foldl' (a: b: a * 256 + b) 0 (g ++ lib.genList (_: 0) (3 - builtins.length g));
        in
        lib.concatMapStrings (d: builtins.elemAt alphabet (lib.mod (v / d) 64)) (
          lib.take (builtins.length g + 1) [
            262144
            4096
            64
            1
          ]
        );
    in
    "android:apk-key-hash:" + lib.concatStrings (lib.genList group ((builtins.length bytes + 2) / 3));

  reconcileConfig = pkgs.writeText "zitadel-reconcile.json" (
    builtins.toJSON {
      url = "http://127.0.0.1:${toString zitadel.settings.Port}";
      domain = zitadel.settings.ExternalDomain;
      stateDir = appsDir;
      inherit patFile;
      inherit (cfg) loginPolicy idps smtp;
      groupsClaimScript = builtins.readFile ./groups-claim.js;
      projects = lib.mapAttrs (_: project: {
        inherit (project) access users roles;
        invite = if project.invite.enable then project.invite.applicationName else null;
        apps = lib.mapAttrs (_: app: {
          inherit (app)
            redirectUris
            envFile
            clientIdFile
            android
            ;
          authMethodType = "OIDC_AUTH_METHOD_TYPE_${lib.toUpper app.authMethod}";
          accessTokenType = "OIDC_TOKEN_TYPE_${lib.toUpper app.accessTokenType}";
          grantTypes = [
            "OIDC_GRANT_TYPE_AUTHORIZATION_CODE"
          ]
          ++ lib.optional app.refreshTokens "OIDC_GRANT_TYPE_REFRESH_TOKEN";
        }) project.apps;
      }) cfg.projects;
    }
  );
in
{
  options.lass.zitadel = {
    loginPolicy = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      example = {
        allowRegister = true;
      };
      description = ''
        Fields of the instance's default login policy, as in Zitadel's admin
        API (PUT /admin/v1/policies/login). Unlisted fields keep their value.
      '';
    };

    smtp = lib.mkOption {
      type = lib.types.nullOr (lib.types.attrsOf lib.types.anything);
      default = null;
      example = {
        senderAddress = "id@example.org";
        senderName = "example.org ID";
        host = "mail.example.org:465";
        tls = true;
        user = "id@example.org";
        passwordFile = "/run/secrets/id-mail-password";
      };
      description = ''
        SMTP provider for the instance's emails (verification codes,
        password resets), as in Zitadel's admin API (POST /admin/v1/smtp),
        with the password read from passwordFile (Zitadel ignores providers
        without one). It is created when missing, updated when it differs
        and activated. Without one, users whose email address is not
        verified cannot finish logging in.
      '';
    };

    idps = lib.mkOption {
      default = { };
      description = ''
        External identity providers, added to the login policy. An IdP whose
        client id or secret is empty is skipped.
      '';
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, ... }:
          {
            options = {
              type = lib.mkOption {
                type = lib.types.enum [
                  "github"
                  "google"
                  "oidc"
                ];
              };
              name = lib.mkOption {
                type = lib.types.str;
                default = name;
                description = "Display name on the login page; the IdP is found by it.";
              };
              issuer = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                description = "Issuer of a generic OIDC IdP (type = \"oidc\").";
              };
              clientId = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
              };
              clientIdFile = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
              };
              clientSecretFile = lib.mkOption { type = lib.types.str; };
              scopes = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = [
                  "openid"
                  "profile"
                  "email"
                ];
              };
              providerOptions = lib.mkOption {
                type = lib.types.attrsOf lib.types.bool;
                default = {
                  isLinkingAllowed = true;
                  isCreationAllowed = true;
                  isAutoUpdate = true;
                };
                description = ''
                  Options of the IdP, as in Zitadel's admin API
                  (zitadel.idp.v1.Options).
                '';
              };
            };
          }
        )
      );
    };

    projects = lib.mkOption {
      default = { };
      description = ''
        Zitadel projects, one per service, in the default organization.
        Projects and apps removed from here are left in Zitadel.
      '';
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, ... }:
          let
            project = name;
          in
          {
            options = {
              access = lib.mkOption {
                type = lib.types.enum [
                  "public"
                  "declarative"
                  "managed"
                ];
                description = ''
                  Who may log in to the project's apps:
                  - public: every user of the instance.
                  - declarative: the users listed in `users`. All other user
                    grants of the project are removed.
                  - managed: users with a user grant on the project, given by
                    an admin in the console.
                '';
              };
              users = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = [ ];
                description = ''
                  Email addresses of the users that get a user grant on the
                  project (access = "declarative"): of users who verified
                  them, or who were created by an admin and have no login
                  yet (invite pending). Not login names: anyone can register
                  a free one that looks like someone's address. Other users
                  are skipped until the next run.
                '';
              };
              invite = {
                enable = lib.mkEnableOption ''
                  creating a user for each address in `users` that no user
                  has yet, with an invite mail to set up a login (as
                  zitadel-invite does)
                '';
                applicationName = lib.mkOption {
                  type = lib.types.str;
                  default = name;
                  description = "Application name in the invite mail.";
                };
              };
              roles = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = [ ];
                example = [ "admin" ];
                description = ''
                  Role keys of the project. Admins give them to users as part
                  of their user grant in the console. With roles, Zitadel
                  asserts them on authentication: the userinfo response
                  carries `urn:zitadel:iam:org:project:roles` (an object) and,
                  through the action groupsClaim (reconcile.py), the same
                  role keys as a flat list in `groups`; both only for the
                  project of the requesting app. Roles removed from here are
                  left in Zitadel.
                '';
              };
              apps = lib.mkOption {
                default = { };
                description = "OIDC web apps of the project.";
                type = lib.types.attrsOf (
                  lib.types.submodule (
                    { name, ... }:
                    {
                      options = {
                        redirectUris = lib.mkOption { type = lib.types.listOf lib.types.str; };
                        authMethod = lib.mkOption {
                          type = lib.types.enum [
                            "basic"
                            "post"
                            "none"
                          ];
                          default = "basic";
                          description = ''
                            How the app sends its client secret to the token
                            endpoint; "none" for a public client without a
                            secret, which has to use PKCE.
                          '';
                        };
                        accessTokenType = lib.mkOption {
                          type = lib.types.enum [
                            "bearer"
                            "jwt"
                          ];
                          default = "bearer";
                          description = ''
                            Opaque bearer access tokens, or JWTs for resource
                            servers that verify tokens themselves.
                          '';
                        };
                        android = lib.mkOption {
                          type = lib.types.nullOr (
                            lib.types.submodule {
                              options = {
                                packageName = lib.mkOption { type = lib.types.str; };
                                sha256CertFingerprints = lib.mkOption {
                                  type = lib.types.listOf lib.types.str;
                                  description = ''
                                    SHA-256 fingerprints of the signing
                                    certificates, as colon-separated
                                    uppercase hex pairs (the form Zitadel
                                    serves, so a reconcile run sees no
                                    difference).
                                  '';
                                };
                              };
                            }
                          );
                          default = null;
                          example = {
                            packageName = "com.example.app";
                            sha256CertFingerprints = [ "AA:BB:…" ];
                          };
                          description = ''
                            Android app that may use the instance's passkeys
                            (Zitadel's app link config of the OIDC app). Zitadel
                            serves it in https://<domain>/.well-known/assetlinks.json
                            with the relations handle_all_urls and
                            get_login_creds. Null leaves the app's setting alone.
                          '';
                        };
                        clientIdFile = lib.mkOption {
                          type = lib.types.str;
                          default = "${appsDir}/${project}-${name}.client-id";
                          description = ''
                            File with just the client id, owned by envFile.owner,
                            for consumers that take the id as a file.
                          '';
                        };
                        refreshTokens = lib.mkOption {
                          type = lib.types.bool;
                          default = false;
                          description = ''
                            Allow the refresh_token grant. Zitadel hands out
                            refresh tokens only when the app requests the
                            offline_access scope.
                          '';
                        };
                        envFile = {
                          path = lib.mkOption {
                            type = lib.types.str;
                            default = "${appsDir}/${project}-${name}.env";
                            description = "Env file with the app's client id and secret (if any).";
                          };
                          owner = lib.mkOption {
                            type = lib.types.str;
                            default = "root";
                          };
                          clientIdVariable = lib.mkOption {
                            type = lib.types.str;
                            default = "CLIENT_ID";
                          };
                          clientSecretVariable = lib.mkOption {
                            type = lib.types.str;
                            default = "CLIENT_SECRET";
                          };
                        };
                      };
                    }
                  )
                );
              };
            };
          }
        )
      );
    };
  };

  config = lib.mkIf zitadel.enable {
    assertions =
      lib.mapAttrsToList (name: project: {
        assertion = project.users == [ ] || project.access == "declarative";
        message = "lass.zitadel.projects.${name}.users needs access = \"declarative\"";
      }) cfg.projects
      ++ lib.mapAttrsToList (name: idp: {
        assertion = (idp.clientId == null) != (idp.clientIdFile == null);
        message = "lass.zitadel.idps.${name} needs exactly one of clientId and clientIdFile";
      }) cfg.idps
      ++ lib.mapAttrsToList (name: idp: {
        assertion = (idp.type == "oidc") == (idp.issuer != null);
        message = "lass.zitadel.idps.${name}.issuer is needed for, and only for, type = \"oidc\"";
      }) cfg.idps;

    services.zitadel.settings.WebAuthNOrigins = lib.unique (
      lib.concatMap (
        project:
        lib.concatMap (
          app: lib.optionals (app.android != null) (map androidOrigin app.android.sha256CertFingerprints)
        ) (lib.attrValues project.apps)
      ) (lib.attrValues cfg.projects)
    );

    services.zitadel.steps.FirstInstance = {
      PatPath = patFile;
      Org.Machine.Machine = {
        Username = "reconcile";
        Name = "zitadel-reconcile";
      };
      # Zitadel's default for tokens without expiry; an empty Pat section
      # creates no token.
      Org.Machine.Pat.ExpirationDate = "9999-01-01T00:00:00Z";
    };
    systemd.services.zitadel.serviceConfig = {
      StateDirectory = "zitadel";
      StateDirectoryMode = "0700";
    };

    systemd.services.zitadel-reconcile = {
      description = "Apply lass.zitadel to Zitadel";
      wantedBy = [ "multi-user.target" ];
      wants = [ "zitadel.service" ];
      after = [ "zitadel.service" ];
      environment.PYTHONUNBUFFERED = "1";
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${
          pkgs.writers.writePython3 "zitadel-reconcile" { } ./reconcile.py
        } ${reconcileConfig}";
        StateDirectory = "zitadel-apps";
        StateDirectoryMode = "0711";
        UMask = "0077";
      };
    };
  };
}
