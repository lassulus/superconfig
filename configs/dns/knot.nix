{
  config,
  lib,
  pkgs,
  ...
}:
let
  ip4 = "95.217.192.59";
  ip6 = "2a01:4f9:4a:4f1a::2";
  # A public zone: signed here, transferred to the Hetzner secondaries
  # (a "Secondary" DNS zone in the Hetzner Console, primaries ip4 and ip6).
  publicZone = domain: {
    inherit domain;
    file = "${./. + "/${domain}.zone"}";
    notify = [
      "hetzner_ip4_1"
      "hetzner_ip4_2"
      "hetzner_ip4_3"
      "hetzner_ip6_1"
      "hetzner_ip6_2"
      "hetzner_ip6_3"
    ];
    acl = [
      "hetzner_ip4_1"
      "hetzner_ip4_2"
      "hetzner_ip4_3"
      "hetzner_ip6_1"
      "hetzner_ip6_2"
      "hetzner_ip6_3"
    ];
    dnssec-signing = true;
    dnssec-policy = "rsa2k";
    # Disable zone file syncing since the zone file is in the read-only Nix store
    # This prevents "flush event failed" errors when knot tries to write DNSSEC updates
    zonefile-sync = "-1";
    # Load zone changes from journal instead of rewriting the zone file
    # Required when DNSSEC signing is enabled with read-only zone files
    # Use difference-no-serial to auto-increment serial based on serial-policy
    zonefile-load = "difference-no-serial";
    serial-policy = "dateserial";
    journal-content = "all";
  };
  # Delegated from lassul.us (NS ns1 only, the Hetzner secondaries never see
  # them) so lego can do DNS-01 for *.review.lassul.us (configs/crit-proxy.nix),
  # *.pds.lassul.us (configs/services/git/pds.nix) and *.c3gsm.lassul.us
  # (configs/services/c3gsm-staging) with RFC2136 updates,
  # without touching the signed main zone.
  acmeZone = domain: {
    inherit domain;
    file = "${pkgs.writeText "${domain}.zone" ''
      @ 3600 IN SOA ns1.lassul.us. acme.lassul.us. 1 7200 3600 86400 60
      @ 3600 IN NS ns1.lassul.us.
    ''}";
    acl = [ "acme_review" ];
    zonefile-sync = "-1";
    zonefile-load = "difference-no-serial";
    journal-content = "all";
  };
  # dyndns = domain:
  #   pkgs.writeText "${domain}.zone" ''
  #     @ 3600 IN SOA ${domain}. ns1.lassul.us. 2023101213 7200 3600 86400 3600

  #     $TTL 300

in
#     @ IN NS ns1.lassul.us.
#   '';
{
  lass.ports."53" = "knot";

  # TSIG key for the acme-review updates, for knot and for lego
  # lego.env is the acme units' EnvironmentFile, read by systemd as root
  secrets.store.knot-acme-review = {
    files."knot-key.conf" = { };
    files."lego.env" = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "knot-acme-review";
          runtimeInputs = [ pkgs.openssl ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            secret=$(openssl rand -base64 32)
            printf 'key:\n  - id: acme-review\n    algorithm: hmac-sha256\n    secret: %s\n' "$secret" \
              > "$out/knot-key.conf"
            printf 'RFC2136_NAMESERVER=%s\nRFC2136_TSIG_ALGORITHM=hmac-sha256.\nRFC2136_TSIG_KEY=acme-review\nRFC2136_TSIG_SECRET=%s\n' \
              ${ip4} "$secret" > "$out/lego.env"
          '';
        }
      );
  };

  services.knot = {
    enable = true;
    # included by knotd, which runs as user knot
    keyFiles = [ "/run/credentials/knot.service/knot-key.conf" ];
    settings = {
      server = {
        listen = [
          "${ip4}@${toString config.lass.servicePorts.knot}"
          "${ip6}@${toString config.lass.servicePorts.knot}"
        ];
      };

      remote = [
        {
          id = "hetzner_ip4_1";
          address = "213.239.242.238@53";
        }
        {
          id = "hetzner_ip4_2";
          address = "213.133.100.103@53";
        }
        {
          id = "hetzner_ip4_3";
          address = "193.47.99.3@53";
        }
        {
          id = "hetzner_ip6_1";
          address = "2a01:4f8:0:a101::a:1@53";
        }
        {
          id = "hetzner_ip6_2";
          address = "2a01:4f8:0:1::5ddc:2@53";
        }
        {
          id = "hetzner_ip6_3";
          address = "2001:67c:192c::add:a3";
        }
      ];

      # to generate TSIG key
      # for i in host; do keymgr -t $i; done
      acl = [
        {
          id = "hetzner_ip4_1";
          address = "213.239.242.238";
          action = "transfer";
        }
        {
          id = "hetzner_ip4_2";
          address = "213.133.100.103";
          action = "transfer";
        }
        {
          id = "hetzner_ip4_3";
          address = "193.47.99.3";
          action = "transfer";
        }
        {
          id = "hetzner_ip6_1";
          address = "2a01:4f8:0:a101::a:1";
          action = "transfer";
        }
        {
          id = "hetzner_ip6_2";
          address = "2a01:4f8:0:1::5ddc:2";
          action = "transfer";
        }
        {
          id = "hetzner_ip6_3";
          address = "2001:67c:192c::add:a3";
          action = "transfer";
        }
        {
          id = "acme_review";
          key = "acme-review";
          address = [
            ip4
            ip6
          ];
          action = "update";
          update-type = [ "TXT" ];
        }
      ];

      mod-rrl = [
        {
          id = "default";
          rate-limit = 200;
          slip = 2;
        }
      ];

      policy = [
        {
          id = "rsa2k";
          algorithm = "RSASHA256";
          ksk-size = 4096;
          zsk-size = 2048;
          nsec3 = true;
        }
      ];

      template = [
        {
          id = "default";
          semantic-checks = "on";
          global-module = "mod-rrl/default";
        }
        {
          id = "master";
          semantic-checks = "on";
          notify = [
            "hetzner_ip4_1"
            "hetzner_ip4_2"
            "hetzner_ip4_3"
            "hetzner_ip6_1"
            "hetzner_ip6_2"
            "hetzner_ip6_3"
          ];
          acl = [
            "hetzner_ip4_1"
            "hetzner_ip4_2"
            "hetzner_ip4_3"
            "hetzner_ip6_1"
            "hetzner_ip6_2"
            "hetzner_ip6_3"
          ];
          zonefile-sync = "-1";
          zonefile-load = "difference-no-serial";
          serial-policy = "dateserial";
          journal-content = "all";
        }
      ];

      zone = [
        (publicZone "lassul.us")
        (publicZone "ulus.io")
        (acmeZone "_acme-challenge.review.lassul.us")
        (acmeZone "_acme-challenge.pds.lassul.us")
        (acmeZone "_acme-challenge.c3gsm.lassul.us")
      ];
    };
  };

  systemd.services.knot.serviceConfig = {
    LoadCredential = "knot-key.conf:${
      config.secrets.store.knot-acme-review.files."knot-key.conf".path
    }";
    # disable to enable auto key generation
    SystemCallFilter = lib.mkForce [ ];
  };

  networking.firewall.allowedTCPPorts = [ config.lass.servicePorts.knot ];
  networking.firewall.allowedUDPPorts = [ config.lass.servicePorts.knot ];
}
