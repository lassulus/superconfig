# Gatus endpoints, the same on every monitoring server. Gatus itself doesn't
# alert: its results are scraped into VictoriaMetrics (with a vantage label
# naming the server) and vmalert alerts on them (GatusEndpointDown).
let
  inherit (import ./default.nix) alwaysOn;

  certValid = "[CERTIFICATE_EXPIRATION] > 336h"; # 14 days

  https = name: url: {
    inherit name url;
    group = "https";
    conditions = [
      "[STATUS] == 200"
      certValid
    ];
  };

  # The primary and the three Hetzner secondaries (configs/dns/knot.nix).
  soa = domain: name: server: {
    name = if domain == "lassul.us" then name else "${domain} ${name}";
    group = "dns";
    url = server;
    dns = {
      query-name = domain;
      query-type = "SOA";
    };
    conditions = [ "[DNS_RCODE] == NOERROR" ];
  };

  tls = name: url: {
    inherit name url;
    group = "mail";
    conditions = [
      "[CONNECTED] == true"
      certValid
    ];
  };

  ping = host: {
    name = host;
    group = "retiolum";
    url = "icmp://${host}.r";
    conditions = [ "[CONNECTED] == true" ];
  };
in
{
  endpoints = map (e: { interval = "2m"; } // e) (
    [
      (https "lassul.us" "https://lassul.us/")
      (https "matrix" "https://matrix.lassul.us/_matrix/client/versions")
      (https "pad" "https://pad.lassul.us/")
      (https "id" "https://id.lassul.us/debug/healthz")
      (https "byoidc" "https://byoidc.lassul.us/healthz")
      (https "paint" "https://paint.lassul.us/")
      (https "audible" "https://audible.lassul.us/healthcheck")
      (https "ntfy" "https://ntfy.lassul.us/v1/health")
      (https "paperless" "https://paperless.lassul.us/accounts/login/")
      (https "cache" "https://cache.lassul.us/nix-cache-info")
      (https "niks3" "https://niks3.lassul.us/health")
      (https "grafana" "https://grafana.lassul.us/api/health")
      (https "browser-sessions" "https://browser.lassul.us/")
      (https "helios" "https://vote.lassul.us/")
      (https "gitea" "https://git.lassul.us/api/healthz")
      (https "nixbot" "https://ci.lassul.us/health")
      (https "mastodon" "https://mastodier.ulus.io/health")
      {
        name = "health-dav";
        group = "https";
        url = "https://health.lassul.us/dav/";
        conditions = [
          "[STATUS] == 401"
          certValid
        ];
      }
      (soa "lassul.us" "ns1" "95.217.192.59")
      (soa "lassul.us" "ns1.first-ns.de" "213.239.242.238")
      (soa "lassul.us" "robotns2.second-ns.de" "213.133.100.103")
      (soa "lassul.us" "robotns3.second-ns.com" "193.47.99.3")
      (soa "ulus.io" "ns1" "95.217.192.59")
      (soa "ulus.io" "ns1.first-ns.de" "213.239.242.238")
      (soa "ulus.io" "robotns2.second-ns.de" "213.133.100.103")
      (soa "ulus.io" "robotns3.second-ns.com" "193.47.99.3")
      (tls "smtps" "tls://mail.lassul.us:465")
      (tls "imaps" "tls://mail.lassul.us:993")
      # Stalwart behind nginx (configs/stalwart): anonymous requests get a
      # session without accounts
      {
        name = "jmap";
        group = "mail";
        url = "https://mail.lassul.us/jmap/session";
        conditions = [
          "[STATUS] == 200"
          "[BODY].apiUrl == https://mail.lassul.us/jmap/"
          certValid
        ];
      }
      {
        name = "caldav";
        group = "mail";
        url = "https://cal.lassul.us/dav/cal/";
        conditions = [
          "[STATUS] == 401"
          certValid
        ];
      }
      (tls "turns" "tls://turn.lassul.us:5349" // { group = "jitsi"; })
      # through nginx's SNI split (configs/services/coms/coturn.nix)
      (tls "turns-443" "tls://turn.lassul.us:443" // { group = "jitsi"; })
      {
        name = "federation";
        group = "matrix";
        url = "https://federationtester.matrix.org/api/report?server_name=lassul.us";
        interval = "30m";
        conditions = [
          "[STATUS] == 200"
          "[BODY].FederationOK == true"
        ];
      }
    ]
    ++ map ping alwaysOn
  );
}
