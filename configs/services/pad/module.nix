{
  lib,
  config,
  pkgs,
  ...
}:
{
  options.clan.hedgedoc = {
    domain = lib.mkOption {
      type = lib.types.str;
      description = "The domain of the hedgedoc instance.";
    };
  };
  config = {
    lass.ports."3091" = "hedgedoc";

    services.hedgedoc = {
      enable = true;
      # Adds the krebspaste upload type (images to p.krebsco.de/image, other
      # files as pastes to p.krebsco.de, GCed after 30 days),
      # allowedUploadMimeTypes = [ "*" ] for any file type, and links
      # non-image uploads as [name](url) instead of embedding them.
      package = pkgs.hedgedoc.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [ ./upload-any-file.patch ];
      });
      settings = {
        allowOrigin = [
          "localhost"
          config.clan.hedgedoc.domain
        ];
        useCDN = true;
        port = config.lass.servicePorts.hedgedoc;
        domain = config.clan.hedgedoc.domain;
        allowFreeURL = true;
        defaultPermission = "freely";
        # No "you are leaving HedgeDoc" interstitial on external links.
        externalLinkWarning = false;
        # Default is 100000 characters per note.
        documentMaxLength = 1000000;
        allowedUploadMimeTypes = [ "*" ];
        imageUploadType = "krebspaste";
        # debug = true;

        # nginx terminates TLS. HedgeDoc only trusts X-Forwarded-For when it
        # does not speak TLS itself; without it every visitor is localhost and
        # all share one rate limit.
        host = "127.0.0.1";
        protocolUseSSL = true;
      };
    };

    systemd.services.hedgedoc.serviceConfig.SystemCallFilter = [
      "fchown"
    ];
    systemd.services.hedgedoc.serviceConfig.MemoryMax = "1G";
    systemd.services.hedgedoc.serviceConfig.Restart = "always";
    systemd.services.hedgedoc.environment.NODE_OPTIONS = "--max-old-space-size=512";

    lass.backup.state.hedgedoc = {
      folders = [ config.services.hedgedoc.settings.uploadsPath ];
      # The database uses a rollback journal and is written often during the
      # day, so the dump waits for its locks instead of failing.
      preBackup = ''
        ${pkgs.sqlite}/bin/sqlite3 -cmd ".timeout 60000" /var/lib/hedgedoc/db.sqlite ".backup /var/backup/hedgedoc.sqlite"
      '';
      readWritePaths = [ "/var/lib/hedgedoc" ];
    };

    systemd.services.hedgedoc.serviceConfig.EnvironmentFile = [
      config.secrets.store.hedgedoc.files."hedgedoc.env".path
    ];
    secrets.store.hedgedoc = {
      files."hedgedoc.env" = { };
      generate =
        { pkgs, ... }:
        lib.getExe (
          pkgs.writeShellApplication {
            name = "hedgedoc";
            runtimeInputs = [
              pkgs.coreutils
              pkgs.pwgen
            ];
            excludeShellChecks = [ "SC2154" ];
            text = ''
              pwgen -s 64 1 > session_secret
              cat >>  "$out/hedgedoc.env" <<EOF
              CMD_SESSION_SECRET=$(cat session_secret)
              EOF
            '';
          }
        );
    };

    services.nginx.virtualHosts.${config.clan.hedgedoc.domain} = {
      enableACME = true;
      forceSSL = true;
      locations."/" = {
        proxyPass = "http://127.0.0.1:${toString config.services.hedgedoc.settings.port}";
        recommendedProxySettings = true;
      };
      # A spam bot on many addresses has made over 5000 pads a day since
      # 2026-12-16, always with this outdated user agent.
      locations."~* ^/new(/|$)" = {
        proxyPass = "http://127.0.0.1:${toString config.services.hedgedoc.settings.port}";
        recommendedProxySettings = true;
        extraConfig = ''
          if ($http_user_agent ~ "Chrome/124\.0\.0\.0 ") {
            return 403;
          }
        '';
      };
      locations."/socket.io/" = {
        proxyPass = "http://127.0.0.1:${toString config.services.hedgedoc.settings.port}";
        recommendedProxySettings = true;
        proxyWebsockets = true;
      };
    };

  };
}
