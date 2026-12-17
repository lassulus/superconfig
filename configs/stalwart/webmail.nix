# Bulwark (pkgs/bulwark), the webmail and calendar for Stalwart: login only
# through the OIDC provider; the browser then talks JMAP to Stalwart with
# the provider's token. A function of the data that differs between
# neoprism (./default.nix) and the NixOS test (./test.nix).
{
  package,
  # Stalwart's JMAP, as the browser and Bulwark itself reach it
  jmapUrl,
  # issuer, and an env file with OAUTH_CLIENT_ID and OAUTH_CLIENT_SECRET
  oidc,
}:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  state = "/var/lib/bulwark";
  # The admin policy, owned here: nothing else writes it (no admin password,
  # no Stalwart admin logs in, JMAP_SERVER_URL from the environment skips
  # the setup wizard). Bulwark fills in its defaults for the rest. "All
  # mail" in the sidebar's unified mailbox (dovecot had virtual.All), on
  # for everyone who hasn't switched it off.
  policy = pkgs.writeText "bulwark-policy.json" (
    builtins.toJSON {
      features.crossAllViewEnabled = true;
      defaults = {
        enableUnifiedMailbox = true;
        enableCrossAllView = true;
      };
    }
  );
in
{
  lass.ports."3460" = "bulwark";

  systemd.services.bulwark = {
    description = "Bulwark webmail";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    environment = {
      HOSTNAME = "127.0.0.1";
      PORT = toString config.lass.servicePorts.bulwark;
      JMAP_SERVER_URL = jmapUrl;
      # Bulwark's own requests go straight to Stalwart
      JMAP_INTERNAL_SERVER_URL = "http://127.0.0.1:${toString config.lass.servicePorts.stalwart-http}";
      OAUTH_ENABLED = "true";
      OAUTH_ONLY = "true";
      OAUTH_ISSUER_URL = oidc.issuer;
      # refresh tokens, so sessions outlive an access token
      OAUTH_EXTRA_SCOPES = "offline_access";
      BULWARK_TELEMETRY = "off";
      BULWARK_UPDATE_CHECK = "off";
      # settings, plugins and the admin dashboard's state; the session
      # secret is generated there on the first start
      ADMIN_DATA_DIR = "${state}/admin";
      # settings (folder toggles too) follow the account to every browser,
      # not kept in the one where they were set
      SETTINGS_SYNC_ENABLED = "true";
      SETTINGS_DATA_DIR = "${state}/settings";
      PLUGIN_SECRETS_DIR = "${state}/plugin-secrets";
      TELEMETRY_DATA_DIR = "${state}/telemetry";
      VERSION_CHECK_DATA_DIR = "${state}/version-check";
    };
    serviceConfig = {
      ExecStartPre = "${pkgs.coreutils}/bin/install -D -m 0600 ${policy} ${state}/admin/policy.json";
      ExecStart = lib.getExe package;
      EnvironmentFile = oidc.envFile;
      DynamicUser = true;
      StateDirectory = "bulwark";
      StateDirectoryMode = "0700";
      Restart = "on-failure";
      # Next.js exits 143 after its graceful shutdown on SIGTERM
      SuccessExitStatus = 143;
      NoNewPrivileges = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
      ];
    };
  };
}
