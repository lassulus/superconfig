# Mail (SMTP, IMAP, ManageSieve, JMAP), the calendar (CalDAV) and the
# webmail of lassul.us: Stalwart (./server.nix) and Bulwark (./webmail.nix),
# which took over from nixos-mailserver (postfix, dovecot, rspamd),
# radicale, roundcube and Calino. Logins: Bulwark through Zitadel
# (id.lassul.us), everything else with an app password from Stalwart
# (tokens below).
{
  self,
  config,
  lib,
  pkgs,
  ...
}:
let
  domain = "lassul.us";
  hostname = "mail.${domain}";
  vars = config.secrets.store;
  packages = self.packages.${pkgs.stdenv.hostPlatform.system};
  certDir = config.security.acme.certs.${hostname}.directory;
  bulwarkPort = toString config.lass.servicePorts.bulwark;
  oidc = {
    issuer = "https://id.${domain}";
    envFile = config.lass.zitadel.projects.mail.apps.bulwark.envFile.path;
  };
  # root-only; the files of the clients elsewhere are copied by hand
  tokenDir = "/var/lib/stalwart-tokens";
  # The house project's mailboxes at its provider (mail.fnord.wtf, the MX of
  # its domains), which others read there too: synced with lass's
  # <domain without its TLD>/<local>/ (./outside-mailboxes.nix),
  # lass sends as them through the provider. One login per mailbox for IMAP
  # and SMTP; its address (the user) and password are the answers to the
  # prompts of the secret outside-<key>, not in the repo.
  outsideMailboxes = {
    account = "lass@${domain}";
    mailboxes = lib.genAttrs [ "buero" "kreislauf" ] (key: {
      host = "mail.fnord.wtf";
      imapPort = 993;
      smtpPort = 465;
      addressFile = vars."outside-${key}".files.address.path;
      passwordFile = vars."outside-${key}".files.password.path;
    });
  };
  stalwartProxyHeaders = ''
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-For $stalwart_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
  '';
in
{
  imports = [
    (import ./server.nix {
      package = packages.stalwart;
      cli = pkgs.stalwart-cli;
      inherit
        domain
        hostname
        tokenDir
        ;
      inherit oidc;
      relayHosts = [
        "127.0.0.1"
        "::1"
      ]
      ++ map (name: self.inputs.kartei.hosts.${name}.nets.retiolum.ip6.addr) [
        "ignavia"
        "coaxmetal"
        "green"
      ];
      credentials = {
        tls-cert = "${certDir}/fullchain.pem";
        tls-key = "${certDir}/key.pem";
        # the key of DKIM selector `mail`, from nixos-mailserver
        dkim = "/var/dkim/${domain}.mail.key";
        admin-password = vars.stalwart-admin.files.password.path;
        admin-env = vars.stalwart-admin.files."admin.env".path;
      };
      accounts = {
        "lass@${domain}".aliases = [
          "postmaster@${domain}"
          "root@${domain}"
          "abuse@${domain}"
          "hostmaster@${domain}"
          "webmaster@${domain}"
          "security@${domain}"
          "noc@${domain}"
          "mailer-daemon@${domain}"
          "nobody@${domain}"
          "lassulus@${domain}"
        ];
        # read + flags on lass's mail (shares)
        "bot@${domain}" = { };
        # Zitadel (configs/zitadel.nix): verification codes and password resets
        "id@${domain}" = { };
        # tranquil-pds (configs/services/git/pds.nix): email verification and
        # password resets
        "pds@${domain}" = { };
        # slopulus, the agent on coaxmetal (configs/hermes-agent/bots/slopulus.nix);
        # hermes@ is its old address, slop@ agentd's.
        "slopulus@${domain}".aliases = [
          "hermes@${domain}"
          "slop@${domain}"
        ];
        # fetched by paperless (configs/services/paperless) via IMAP
        "scan@${domain}" = { };
      };
      catchAll.${domain} = "lass@${domain}";
      inherit outsideMailboxes;
      # retiolum-internal mail (cron, root@neoprism.r from other krebs hosts)
      rewriteDomains."neoprism.r" = "lass@${domain}";
      lists = {
        # Google account for glotz.lassul.us's YouTube downloads (configs/tv.nix)
        "hermes_youtube@${domain}".members = [
          "slopulus@${domain}"
          "lass@${domain}"
        ];
        "40c3@${domain}".externalMembersFile = vars.mailserver-40c3.files."virtual".path;
      };
      copies."slopulus@${domain}" = [ "lass@${domain}" ];
      shares = [
        {
          owner = "lass@${domain}";
          grantee = "bot@${domain}";
          type = "Mailbox";
          # IMAP lrsw: no insert, delete or expunge
          rights = [
            "mayReadItems"
            "maySetSeen"
            "maySetKeywords"
          ];
        }
        {
          # slopulus reads and writes lass's calendar
          owner = "lass@${domain}";
          grantee = "slopulus@${domain}";
          type = "Calendar";
          rights = [
            "mayReadItems"
            "mayWriteAll"
          ];
        }
      ];
      # Copied by hand: lass-imap (phone and mail clients), lass-caldav
      # (DAVx⁵), bot-imap, slopulus-{mail,caldav} (coaxmetal's
      # slopulus-stalwart var), lass-hermes (its slopulus-lass-calendar var).
      # scan-imap goes into paperless' mail account
      # by itself (configs/services/paperless).
      tokens = [
        {
          account = "lass@${domain}";
          client = "imap";
        }
        {
          account = "lass@${domain}";
          client = "caldav";
        }
        {
          account = "lass@${domain}";
          client = "book";
          restart = [ "book.service" ];
        }
        {
          account = "bot@${domain}";
          client = "imap";
        }
        {
          account = "id@${domain}";
          client = "smtp";
          restart = [ "zitadel-reconcile.service" ];
        }
        {
          account = "pds@${domain}";
          client = "smtp";
          envVar = "MAIL_SMARTHOST_PASSWORD";
          restart = [ "tranquil-pds.service" ];
        }
        {
          account = "scan@${domain}";
          client = "imap";
          restart = [ "paperless-scan-mail-account.service" ];
        }
        {
          account = "slopulus@${domain}";
          client = "mail";
        }
        {
          account = "slopulus@${domain}";
          client = "caldav";
        }
        {
          # Reminders are per user in Stalwart: through the share slopulus
          # sees and sets only its own. With this one it reads lass's and
          # adds, changes and deletes his events; it can do nothing else.
          account = "lass@${domain}";
          client = "hermes";
          permissions = [
            "authenticate"
            "davCalPropFind"
            "davCalQuery"
            "davCalGet"
            "davCalMultiGet"
            "davCalPut"
            "davCalDelete"
          ];
        }
        {
          # ./outside-mailboxes.nix: what mbsync does over IMAP, nothing
          # else (no JMAP, no SMTP, no deleting or renaming folders)
          account = outsideMailboxes.account;
          client = "mbsync";
          restart = [ "outside-mailboxes.service" ];
          permissions = [
            "authenticate"
            "imapAuthenticate"
            "imapCapability"
            "imapEnable"
            "imapNamespace"
            "imapList"
            "imapSelect"
            "imapFetch"
            "imapStore"
            "imapAppend"
            "imapExpunge"
            "imapCreate"
          ];
        }
      ];
    })
    (import ./outside-mailboxes.nix {
      inherit outsideMailboxes;
      tokenFile = "${tokenDir}/${outsideMailboxes.account}-mbsync";
      certFile = "${certDir}/fullchain.pem";
    })
    (import ./webmail.nix {
      package = packages.bulwark;
      jmapUrl = "https://${hostname}";
      inherit oidc;
    })
    ./calendar.nix
    ./notmuch.nix
    # the outside mailboxes' logins (a module of its own: secrets.store has
    # entries below)
    {
      secrets.store = lib.mapAttrs' (
        key: box:
        lib.nameValuePair "outside-${key}" {
          prompts.address.description = "Address of the outside mailbox ${key} at ${box.host} (also its IMAP and SMTP user)";
          prompts.password.description = "Password of the outside mailbox ${key} at ${box.host}";
          files.address = { };
          files.password = { };
          generate =
            { pkgs, ... }:
            lib.getExe (
              pkgs.writeShellApplication {
                name = "outside-${key}";
                runtimeInputs = [ pkgs.coreutils ];
                excludeShellChecks = [ "SC2154" ];
                text = ''
                  tr -d '[:space:]' < "$prompts/address" > "$out/address"
                  cat "$prompts/password" > "$out/password"
                '';
              }
            );
        }
      ) outsideMailboxes.mailboxes;
    }
  ];

  # the OIDC client's id and secret
  systemd.services.stalwart = {
    wants = [ "zitadel-reconcile.service" ];
    after = [ "zitadel-reconcile.service" ];
  };
  # Stalwart loads the 40c3 recipients and the outside mailboxes' logins as
  # credentials at its start: a deploy changing them restarts it.
  # outside-mailboxes reads its credentials anew on every run.
  systemd.paths.stalwart-secrets = {
    wantedBy = [ "multi-user.target" ];
    pathConfig.PathChanged = [
      vars.mailserver-40c3.files."virtual".path
    ]
    ++ lib.concatMap (key: [
      vars."outside-${key}".files.address.path
      vars."outside-${key}".files.password.path
    ]) (lib.attrNames outsideMailboxes.mailboxes);
  };
  systemd.services.stalwart-secrets = {
    description = "Restart Stalwart for changed secrets";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${config.systemd.package}/bin/systemctl try-restart stalwart.service";
    };
  };
  systemd.services.bulwark = {
    wants = [ "zitadel-reconcile.service" ];
    after = [ "zitadel-reconcile.service" ];
  };

  # Only lass may log in. Stalwart checks the tokens at Zitadel's
  # introspection endpoint as this client; Zitadel calls a token active only
  # if its audience contains this project, so tokens issued to other
  # lassul.us ID apps are refused.
  lass.zitadel.projects.mail = {
    access = "declarative";
    users = [ "lass@${domain}" ];
    apps.bulwark = {
      # one per language of Bulwark's UI
      redirectUris = map (locale: "https://${hostname}/${locale}/auth/callback") [
        "en"
        "de"
      ];
      # Bulwark sends the client secret in the token request body
      authMethod = "post";
      refreshTokens = true;
      envFile = {
        clientIdVariable = "OAUTH_CLIENT_ID";
        clientSecretVariable = "OAUTH_CLIENT_SECRET";
      };
    };
  };

  # nginx gets the certificate (HTTP-01), Stalwart reads it.
  security.acme.certs.${hostname} = {
    group = "lasscert";
    webroot = "/var/lib/acme/acme-challenge";
    reloadServices = [ "stalwart.service" ];
  };
  users.groups.lasscert.members = [ "nginx" ];

  # Stalwart's store (RocksDB, mail included) is copied while the server is
  # stopped, the live files would not make a consistent backup. mbsync's
  # state (./outside-mailboxes.nix) with it, while mbsync is not running: a
  # store and a state of different times make mbsync expunge or copy again.
  lass.backup.state.stalwart = {
    folders = [
      "/var/dkim"
      tokenDir
    ];
    preBackup = ''
      rm -rf /var/backup/stalwart /var/backup/outside-mailboxes
      systemctl stop outside-mailboxes.timer outside-mailboxes.service stalwart.service
      trap 'systemctl start stalwart.service outside-mailboxes.timer' EXIT
      cp -a /var/lib/stalwart /var/backup/stalwart
      # there after mbsync's first run
      if [ -d /var/lib/private/outside-mailboxes ]; then
        cp -a /var/lib/private/outside-mailboxes /var/backup/outside-mailboxes
      fi
    '';
  };

  # mail.lassul.us: Bulwark, and Stalwart's JMAP for Bulwark and other clients
  services.nginx.virtualHosts.${hostname} = {
    forceSSL = true;
    useACMEHost = hostname;
    locations."/" = {
      proxyPass = "http://127.0.0.1:${bulwarkPort}";
      recommendedProxySettings = true;
      proxyWebsockets = true;
    };
    locations."= /.well-known/jmap" = {
      proxyPass = "http://127.0.0.1:${toString config.lass.servicePorts.stalwart-http}";
      extraConfig = stalwartProxyHeaders;
    };
    locations."/jmap/" = {
      proxyPass = "http://127.0.0.1:${toString config.lass.servicePorts.stalwart-http}";
      # JMAP push (WebSocket, EventSource) and uploads
      proxyWebsockets = true;
      extraConfig = stalwartProxyHeaders + ''
        client_max_body_size 50M;
        proxy_buffering off;
      '';
    };
  };
  # Stalwart takes the client's address from X-Forwarded-For and answers
  # 400 to a loopback address there (a spoofed one, to it): clients on this
  # host (stalwart-cutover's vandelay, checks) send none, which it accepts
  # from its local peer nginx. Also for CalDAV (./calendar.nix).
  services.nginx.appendHttpConfig = ''
    map $remote_addr $stalwart_forwarded_for {
      127.0.0.1 "";
      ::1 "";
      default $remote_addr;
    }
  '';

  # Thunderbird autoconfig
  services.nginx.virtualHosts."autoconfig.${domain}" = {
    forceSSL = true;
    enableACME = true;
    locations."= /mail/config-v1.1.xml".extraConfig = ''
      default_type application/xml;
      return 200 '<?xml version="1.0" encoding="UTF-8"?>
        <clientConfig version="1.1">
          <emailProvider id="${domain}">
            <domain>${domain}</domain>
            <displayName>${domain} Mail</displayName>
            <displayShortName>${domain}</displayShortName>
            <incomingServer type="imap">
              <hostname>${hostname}</hostname>
              <port>${toString config.lass.servicePorts.stalwart-imaps}</port>
              <socketType>SSL</socketType>
              <authentication>password-cleartext</authentication>
              <username>%EMAILADDRESS%</username>
            </incomingServer>
            <outgoingServer type="smtp">
              <hostname>${hostname}</hostname>
              <port>${toString config.lass.servicePorts.stalwart-submissions}</port>
              <socketType>SSL</socketType>
              <authentication>password-cleartext</authentication>
              <username>%EMAILADDRESS%</username>
            </outgoingServer>
          </emailProvider>
        </clientConfig>';
    '';
  };

  # Fallback admin of stalwart-apply and stalwart-reconcile.
  secrets.store.stalwart-admin = {
    files.password = { };
    files."admin.env" = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "stalwart-admin";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.mkpasswd
            pkgs.pwgen
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            pwgen -s 32 1 | tr -d '\n' > "$out/password"
            printf 'STALWART_RECOVERY_ADMIN=admin:%s\n' \
              "$(mkpasswd -sm bcrypt < "$out/password")" > "$out/admin.env"
          '';
        }
      );
  };

  # 40c3@ list; recipients stay out of the repo and the nix store
  secrets.store.mailserver-40c3 = {
    prompts.recipients.description = "40c3@lassul.us recipients, one per line";
    files."virtual" = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "mailserver-40c3";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.gnused
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            printf '40c3@lassul.us %s\n' \
              "$(sed 's/[[:space:]]//g; /^$/d' "$prompts/recipients" | paste -sd,)" > "$out/virtual"
          '';
        }
      );
  };

  # where book, Zitadel and tranquil-pds read their app password
  _module.args.stalwartTokenDir = tokenDir;
}
