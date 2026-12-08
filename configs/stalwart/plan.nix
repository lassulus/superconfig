# Stalwart's configuration as a `stalwart-cli apply` plan (operations in
# order, parents first); ./plan.py fills in what is not in the store. The
# types it reconciles hold only what is declared here; singletons get only
# the declared fields, the rest stays at Stalwart's defaults.
{
  lib,
  domain,
  hostname,
  relayHosts,
  oidc,
  accounts,
  catchAll,
  rewriteDomains,
  lists,
  copies,
  ports,
  spamFilterRules,
  credential,
}:
let
  # plan ids: #dom-lassul.us, #acc-lass@lassul.us
  ref = prefix: name: "#${prefix}-${name}";
  localPart = address: lib.head (lib.splitString "@" address);
  domainOf = address: lib.last (lib.splitString "@" address);
  domains = lib.unique (
    [ domain ]
    ++ lib.attrNames catchAll
    ++ map domainOf (
      lib.attrNames accounts
      ++ lib.concatMap (account: account.aliases or [ ]) (lib.attrValues accounts)
      ++ lib.attrNames lists
    )
  );
  # an address of a domain of the plan
  nameAt = address: {
    name = localPart address;
    domainId = ref "dom" (domainOf address);
  };

  # JSON encoding of Stalwart's objects: sets and lists are objects
  set = items: lib.genAttrs items (_: true);
  objectList = items: lib.listToAttrs (lib.imap0 (i: lib.nameValuePair (toString i)) items);
  expression = cases: default: {
    match = objectList (
      map (case: {
        "if" = case.name;
        "then" = case.value;
      }) cases
    );
    "else" = default;
  };
  file = name: {
    "@type" = "File";
    filePath = credential name;
  };

  trusted = "(${lib.concatMapStringsSep " || " (ip: "remote_ip == '${ip}'") relayHosts})";
  # mail from outside, not the relay hosts'
  inbound = "local_port == ${toString ports.stalwart-smtp} && !${trusted}";
  checkInbound = expression [ (lib.nameValuePair inbound "relaxed") ] "disable";

  # Copies, and lists with outside members send with the envelope sender
  # owner-<list> (what SRS did for postfix): it passes SPF at the members'
  # servers, and bounces go to the catch-all instead of the original sender.
  forwarding = ''
    require ["envelope", "copy", "variables"];
  ''
  + lib.concatStrings (
    lib.mapAttrsToList (from: tos: ''
      if envelope :is "to" "${from}" { ${lib.concatMapStrings (to: ''redirect :copy "${to}"; '') tos}}
    '') copies
  )
  + lib.concatMapStrings (list: ''
    if address :is ["to", "cc"] "${list}" { set "envelope.from" "owner-${list}"; }
  '') (lib.attrNames (lib.filterAttrs (_: list: list ? externalMembersFile) lists));

  reconcile = object: matchOn: value: {
    "@type" = "reconcile";
    inherit object matchOn value;
  };
  update = object: value: {
    "@type" = "update";
    inherit object value;
  };
  listener = name: protocol: bind: implicitTls: {
    inherit name protocol implicitTls;
    bind = set [ bind ];
  };
in
[
  (reconcile "NetworkListener" [ "name" ] {
    smtp = listener "smtp" "smtp" "[::]:${toString ports.stalwart-smtp}" false;
    submissions = listener "submissions" "smtp" "[::]:${toString ports.stalwart-submissions}" true;
    imaps = listener "imaps" "imap" "[::]:${toString ports.stalwart-imaps}" true;
    sieve = listener "sieve" "manageSieve" "[::]:${toString ports.stalwart-managesieve}" false;
    # behind nginx
    http = listener "http" "http" "127.0.0.1:${toString ports.stalwart-http}" false // {
      useTls = false;
    };
  })
  (reconcile "Certificate" [ "certificate" ] {
    cert = {
      certificate = file "tls-cert";
      privateKey = file "tls-key";
    };
  })
  (reconcile "Domain" [ "name" ] (
    lib.listToAttrs (
      map (
        name:
        lib.nameValuePair "dom-${name}" {
          inherit name;
          # the key of selector `mail` below, the certificate from ACME
          dkimManagement."@type" = "Manual";
          certificateManagement."@type" = "Manual";
        }
      ) domains
    )
  ))
  (reconcile "DkimSignature" [ "domainId" "selector" ] {
    dkim = {
      "@type" = "Dkim1RsaSha256";
      domainId = ref "dom" domain;
      selector = "mail";
      privateKey = file "dkim";
      publicKey."$env" = "DKIM_PUBLIC_KEY";
    };
  })
  (reconcile "Directory" [ "description" ] {
    oidc = {
      "@type" = "Oidc";
      description = oidc.issuer;
      issuerUrl = oidc.issuer;
      claimUsername = "email";
      opaqueTokenValidation = "introspection";
      introspectionClientId."$env" = "OAUTH_CLIENT_ID";
      introspectionClientSecret = {
        "@type" = "EnvironmentVariable";
        variableName = "OAUTH_CLIENT_SECRET";
      };
      # the provider calls a token active only for this client's project
      skipAudienceValidation = true;
      # its tokens carry no JMAP scopes
      unscopedTokens = "interoperable";
    };
  })
  (update "Authentication" { directoryId = "#oidc"; })
  (reconcile "Account" [ "name" "domainId" ] (
    lib.mapAttrs' (
      address: account:
      lib.nameValuePair "acc-${address}" (
        nameAt address
        // {
          "@type" = "User";
          aliases = objectList (map nameAt (account.aliases or [ ]));
        }
      )
    ) accounts
  ))
  (reconcile "MailingList" [ "name" "domainId" ] (
    lib.mapAttrs' (
      address: list:
      lib.nameValuePair "list-${address}" (
        nameAt address
        // {
          recipients."$addresses" = {
            add = list.members or [ ];
            file = if list ? externalMembersFile then "${address}.members" else null;
            skip = address;
          };
        }
      )
    ) lists
  ))
]
++ lib.mapAttrsToList (
  name: address: update "Domain" { catchAllAddress = address; } // { id = ref "dom" name; }
) catchAll
++ [
  (update "SystemSettings" {
    defaultHostname = hostname;
    defaultDomainId = ref "dom" domain;
    defaultCertificateId = "#cert";
  })
  (reconcile "SieveSystemScript" [ "name" ] {
    forwarding = {
      name = "forwarding";
      contents = forwarding;
      isActive = true;
    };
  })
  (update "MtaStageData" {
    script = expression [ ] "'forwarding'";
    enableSpamFilter = expression [ (lib.nameValuePair inbound "true") ] "false";
    # only mail sent here: authenticated or from a relay host
    dkimSignDomain = expression [
      (lib.nameValuePair "(!is_empty(authenticated_as) || ${trusted}) && sender_domain == '${domain}'" "'${domain}'")
    ] "false";
  })
  # No inbound throttles, as postfix had none (Stalwart inserts its defaults
  # whenever there is no throttle at all, hence a disabled one).
  (reconcile "MtaInboundThrottle" [ "description" ] {
    none = {
      description = "none (postfix had none)";
      enable = false;
      key = set [ "remoteIp" ];
      rate = {
        count = 1;
        period = 1000;
      };
    };
  })
  # a short EHLO name (cron mail from the krebs hosts) only for the relay
  # hosts, as postfix's permit_mynetworks before reject_non_fqdn_helo_hostname
  (update "MtaStageEhlo" {
    rejectNonFqdn = expression [ (lib.nameValuePair inbound "true") ] "false";
  })
  (update "MtaStageRcpt" {
    allowRelaying = expression [
      (lib.nameValuePair "!is_empty(authenticated_as) || ${trusted}" "true")
    ] "false";
    rewrite = expression (lib.mapAttrsToList (
      name: address: lib.nameValuePair "rcpt_domain == '${name}'" "'${address}'"
    ) rewriteDomains) "false";
  })
  (update "SenderAuth" {
    spfEhloVerify = checkInbound;
    spfFromVerify = checkInbound;
    dmarcVerify = checkInbound;
    reverseIpVerify = checkInbound;
  })
  # nothing downloaded: no ASN/geo databases, the spam filter's rules from
  # the package. (An empty store's first start still gets Stalwart's ASN
  # default, inserted only while the store has no Asn, which disabling it
  # does not write; the next start's plan disables it.)
  (update "Asn" { "@type" = "Disabled"; })
  (update "SpamSettings" { spamFilterRulesUrl = "file://${spamFilterRules}"; })
  (reconcile "Application" [ "description" ] {
    webui = {
      description = "Stalwart Web Interface";
      enable = false;
      resourceUrl = "https://github.com/stalwartlabs/webui/releases/download/v2/webui.zip";
      urlPrefix = set [
        "/admin"
        "/account"
      ];
    };
  })
  # to the journal through stdout: the Journal tracer leaves only the
  # event's title in the message
  (reconcile "Tracer" [ "level" ] {
    stdout = {
      "@type" = "Stdout";
      level = "info";
    };
  })
  # failed logins too (debug by default): who trips the login ban
  (reconcile "EventTracingLevel" [ "event" ] {
    auth-failed = {
      event = "auth.failed";
      level = "info";
    };
  })
  # DNSSEC-validating kresd
  (update "DnsResolver" {
    "@type" = "Custom";
    servers = objectList [ { address = "127.0.0.1"; } ];
  })
  # behind nginx
  (update "Http" { clientIpSource = "xForwardedFor"; })
  # dovecot's folder names (lass's \Archive is "archive")
  (update "Email" {
    defaultFolders = {
      sent.name = "Sent";
      trash.name = "Trash";
      junk.name = "Junk";
      archive.name = "archive";
    };
  })
  # radicale's path of the calendar (lass/calendar)
  (update "Calendar" {
    defaultHrefName = "calendar";
    defaultDisplayName = "Calendar";
  })
]
