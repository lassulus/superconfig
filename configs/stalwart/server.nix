# Stalwart 1.x (SMTP, IMAP, ManageSieve, JMAP, CalDAV) as lassul.us runs
# it; a function of the data that differs between neoprism (./default.nix)
# and the NixOS test (./test.nix).
#
# Stalwart 1.x reads only its datastore from the config file (config.json);
# everything else is in the datastore as JMAP objects. services.stalwart
# writes a TOML file for 0.15, so this is a unit of its own: before every
# start, Stalwart runs once in recovery mode on the HTTP port and
# `stalwart-cli apply` applies ./plan.nix (listeners, certificate, OIDC
# directory, domains, DKIM, accounts, lists, MTA rules); then it starts
# normally with that state. After the start, stalwart-reconcile
# (./reconcile.py) creates the app passwords (Stalwart makes them up, see
# `tokens`) and the shares.
#
# Logins: tokens of the OIDC provider (Bulwark's) are checked at its
# introspection endpoint; without an enterprise license that directory
# serves every domain, so it refuses passwords: everything else logs in
# with app passwords. The fallback admin (STALWART_RECOVERY_ADMIN) is for
# the apply and reconcile only, and impersonates accounts as
# `<account>%admin`.
{
  # pkgs/stalwart and stalwart-cli
  package,
  cli,
  domain,
  hostname,
  # relay without login (cron mail, book, docuseal), like postfix's mynetworks
  relayHosts,
  # OIDC provider whose tokens log in, and its client for the introspection
  # endpoint: an env file with OAUTH_CLIENT_ID and OAUTH_CLIENT_SECRET
  oidc,
  # tls-cert, tls-key, dkim (selector `mail` of `domain`), admin-password,
  # admin-env (STALWART_RECOVERY_ADMIN=admin:<bcrypt hash of admin-password>)
  credentials,
  # address -> { aliases ? [ ] }
  accounts,
  # domain -> address getting the mail of unknown addresses
  catchAll,
  # domain -> address getting all of its mail: domains Stalwart cannot hold
  # (it refuses a TLD outside the public suffix list, like retiolum's .r),
  # rewritten at RCPT TO
  rewriteDomains,
  # address -> { members ? [ ], externalMembersFile ? (addresses, separated
  # by spaces or commas; the list's own address is skipped) }
  lists,
  # mail to an address also goes to these addresses
  copies,
  # { account, mailboxes = { <key> = { host, smtpPort, addressFile,
  # passwordFile, ... }; } }: mailboxes at an outside provider whose
  # addresses `account` sends as, through the provider's submission port
  # (smtpPort, implicit TLS) logged in as the address. The address is read
  # from its file at every start (./plan.py), it is in neither the plan
  # nor the Nix store
  outsideMailboxes,
  # { owner, grantee, type (Mailbox or Calendar), rights (JMAP) }: on all of
  # the owner's mailboxes or calendars
  shares,
  # { account, client, envVar ? null, restart ? [ ], permissions ? null }:
  # an app password, created once and written to tokenDir/<account>-<client>
  # (as `<envVar>=<token>` if set), limited to the listed permissions if
  # set; the units in restart are restarted after a new one
  tokens,
  tokenDir,
}:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  ports = config.lass.servicePorts;
  url = "http://127.0.0.1:${toString ports.stalwart-http}";
  credentialDir = "/run/credentials/stalwart.service";

  configJson = pkgs.writeText "stalwart.json" (
    builtins.toJSON {
      "@type" = "RocksDb";
      path = "/var/lib/stalwart/db";
    }
  );

  plan = pkgs.writeText "stalwart-plan.json" (
    builtins.toJSON (
      import ./plan.nix {
        inherit
          lib
          domain
          hostname
          relayHosts
          oidc
          accounts
          catchAll
          rewriteDomains
          lists
          copies
          outsideMailboxes
          ;
        spamFilterRules = "${package.spam-filter}/spam-filter-rules.json.gz";
        inherit ports;
        credential = name: "${credentialDir}/${name}";
      }
    )
  );

  # the recovery-mode instance, then the plan
  applyPlan = pkgs.writeShellScript "stalwart-apply" ''
    set -euo pipefail
    # stalwart-cli's cache
    export XDG_CACHE_HOME=$CACHE_DIRECTORY
    # the DKIM key's public half (p= of its DNS record)
    DKIM_PUBLIC_KEY=$(${lib.getExe pkgs.openssl} pkey -pubout -outform DER \
      -in "$CREDENTIALS_DIRECTORY/dkim" | ${pkgs.coreutils}/bin/base64 -w0)
    export DKIM_PUBLIC_KEY
    STALWART_RECOVERY_MODE=1 STALWART_RECOVERY_MODE_BIND=127.0.0.1 \
      STALWART_RECOVERY_MODE_PORT=${toString ports.stalwart-http} \
      ${lib.getExe package} --config=${configJson} &
    pid=$!
    trap 'kill $pid; wait $pid || true' EXIT
    # ready (on a fresh store only after its first start's downloads fail),
    # or gone
    until ${lib.getExe pkgs.curl} -sf -o /dev/null ${url}/healthz/live; do
      kill -0 $pid
      sleep 1
    done
    ${lib.getExe pkgs.python3} ${./plan.py} ${plan} |
      STALWART_URL=${url} STALWART_USER=admin \
      STALWART_PASSWORD=$(< "$CREDENTIALS_DIRECTORY/admin-password") \
      ${lib.getExe cli} apply --stdin --quiet
  '';

  # external list members go in as credentials too
  memberFiles = lib.mapAttrs' (
    name: list: lib.nameValuePair "${name}.members" list.externalMembersFile
  ) (lib.filterAttrs (_: list: list ? externalMembersFile) lists);

  reconcileConfig = pkgs.writeText "stalwart-reconcile.json" (
    builtins.toJSON {
      inherit url shares tokenDir;
      tokens = map (
        token:
        {
          envVar = null;
          restart = [ ];
          permissions = null;
        }
        // token
      ) tokens;
    }
  );
in
{
  lass.ports = {
    "25" = "stalwart-smtp";
    "465" = "stalwart-submissions";
    "993" = "stalwart-imaps";
    "4190" = "stalwart-managesieve";
    # plain HTTP behind nginx: JMAP, CalDAV
    "8775" = "stalwart-http";
  };

  networking.firewall.allowedTCPPorts = [
    ports.stalwart-smtp
    ports.stalwart-submissions
    ports.stalwart-imaps
    ports.stalwart-managesieve
  ];

  # DNSSEC-validating resolver for the spam filter's lookups (DNSBLs refuse
  # public resolvers)
  services.kresd.enable = true;

  users.users.stalwart = {
    isSystemUser = true;
    group = "stalwart";
  };
  users.groups.stalwart = { };

  systemd.services.stalwart = {
    description = "Stalwart";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    restartTriggers = [ plan ];
    environment = {
      STALWART_HOSTNAME = hostname;
      # JMAP's session object takes its URLs from here
      STALWART_PUBLIC_URL = "https://${hostname}";
    };
    serviceConfig = {
      Type = "notify";
      User = "stalwart";
      Group = "stalwart";
      StateDirectory = "stalwart";
      StateDirectoryMode = "0700";
      CacheDirectory = "stalwart";
      CacheDirectoryMode = "0700";
      LoadCredential =
        lib.mapAttrsToList (name: file: "${name}:${file}") (
          builtins.removeAttrs credentials [ "admin-env" ]
        )
        ++ lib.mapAttrsToList (name: file: "${name}:${file}") memberFiles
        ++ lib.concatLists (
          lib.mapAttrsToList (key: box: [
            "outside-${key}-address:${box.addressFile}"
            "outside-${key}-password:${box.passwordFile}"
          ]) outsideMailboxes.mailboxes
        );
      EnvironmentFile = [
        credentials.admin-env
        oidc.envFile
      ];
      ExecStartPre = applyPlan;
      ExecStart = "${lib.getExe package} --config=${configJson}";
      # rereads the certificate
      ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
      Restart = "on-failure";
      RestartSec = 5;
      LimitNOFILE = 65536;
      AmbientCapabilities = "CAP_NET_BIND_SERVICE";
      CapabilityBoundingSet = "CAP_NET_BIND_SERVICE";
      UMask = "0077";
      NoNewPrivileges = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictAddressFamilies = [
        "AF_UNIX"
        "AF_INET"
        "AF_INET6"
        "AF_NETLINK"
      ];
      SystemCallArchitectures = "native";
    };
  };

  # App passwords and shares after every start of Stalwart (a new mailbox
  # gets its shares at the next start).
  systemd.services.stalwart-reconcile = {
    wantedBy = [ "multi-user.target" ];
    requires = [ "stalwart.service" ];
    after = [ "stalwart.service" ];
    restartTriggers = [ reconcileConfig ];
    # systemctl, for the restarts after a new app password
    path = [ config.systemd.package ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      StateDirectory = lib.removePrefix "/var/lib/" tokenDir;
      StateDirectoryMode = "0700";
      UMask = "0077";
      LoadCredential = "admin-password:${credentials.admin-password}";
      ExecStartPre = "${lib.getExe pkgs.curl} -sf -o /dev/null --retry 30 --retry-connrefused --retry-delay 1 ${url}/healthz/ready";
      ExecStart = "${lib.getExe pkgs.python3} ${./reconcile.py} ${reconcileConfig}";
      # e.g. rate-limited right after an import
      Restart = "on-failure";
      RestartSec = "10s";
    };
  };
}
