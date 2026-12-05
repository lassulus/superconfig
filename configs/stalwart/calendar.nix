# CalDAV on cal.lassul.us (Stalwart). The one and only calendar is lass's
# default calendar (https://cal.lassul.us/dav/cal/lass%40lassul.us/calendar/):
# own events (phone via DAVx⁵, Bulwark on mail.lassul.us), booking requests
# and bookings mirrored by tools/book (configs/book.nix, which also serves
# the busy feed /busy/ here), and whatever slopulus adds (shared in
# ./default.nix).
{ config, ... }:
let
  stalwart = "http://127.0.0.1:${toString config.lass.servicePorts.stalwart-http}";
  caldav = {
    proxyPass = stalwart;
    extraConfig = ''
      proxy_set_header X-Forwarded-For $stalwart_forwarded_for;
      proxy_set_header Host $host;
    '';
  };
in
{
  # Browsers opening the bare domain get the webmail's calendar; CalDAV
  # clients probing the root (PROPFIND /) are sent to Stalwart's CalDAV root.
  services.nginx.appendHttpConfig = ''
    # Top-level navigations send no Origin.
    map "$request_method:$http_origin" $caldav_root_redirect {
      default 0;
      "GET:" 1;
    }
  '';
  services.nginx.virtualHosts."cal.lassul.us" = {
    forceSSL = true;
    enableACME = true;
    locations."= /".extraConfig = ''
      if ($caldav_root_redirect) {
        return 302 https://mail.lassul.us/calendar;
      }
      return 308 /dav/cal/;
    '';
    locations."/dav/" = caldav;
    locations."/.well-known/caldav" = caldav;
  };
}
