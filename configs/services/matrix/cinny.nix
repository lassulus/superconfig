{ pkgs, ... }:
let
  cinny = pkgs.cinny.override {
    cinny-unwrapped = pkgs.cinny-unwrapped.overrideAttrs (old: {
      # Quack (https://www.youtube.com/watch?v=Fw3RB7xnb80) instead of the
      # stock chime; vite content-hashes it into assets/ at build time.
      postPatch = (old.postPatch or "") + ''
        cp ${./notification.ogg} public/sound/notification.ogg
      '';
    });
    conf = {
      defaultHomeserver = 0;
      homeserverList = [ "lassul.us" ];
      allowCustomHomeservers = true;
    };
  };
in
{
  services.nginx.virtualHosts."matrix.lassul.us" = {
    root = cinny;
    locations = {
      "/".tryFiles = "$uri /index.html";
      # Store files have mtime=1970; without an explicit Cache-Control a browser
      # may heuristically cache the entry HTML for a long time and not pick up a
      # new build on reload. Force revalidation of index.html (cheap via etag),
      # and let the content-hashed assets cache hard.
      "= /index.html".extraConfig = ''
        add_header Cache-Control "no-cache";
      '';
      "/assets/".extraConfig = ''
        add_header Cache-Control "public, max-age=31536000, immutable";
      '';
    };
  };
}
