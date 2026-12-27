# yellow's download dir as a listing (fancyindex) on yellow.r, public on
# flax.lassul.us (proxy.nix on neoprism). Every folder page links
# <folder>/?zip (a relative "?zip" link points at the page's own folder):
# flax-zip (./flax-zip.py) answers it with the file list, from which mod_zip
# streams the folder as an uncompressed zip. /index is the file list
# flaxget fetches. Tested in ./download-test.nix.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  dir = "/var/download";
  # also link and serve the whole download dir as one zip
  zipRoot = false;
  listing = ''
    fancyindex on;
    include ${pkgs.nginx}/conf/mime.types;
    include ${pkgs.writeText "extrMime" ''
      types {
        video/webm mkv;
      }
    ''};
  '';
in
{
  lass.ports."8098" = "flax-zip";

  services.nginx = {
    enable = true;
    package = pkgs.nginx.override {
      modules = with pkgs.nginxModules; [
        fancyindex
        zip
      ];
    };
    virtualHosts."yellow.r" = {
      serverAliases = [ "flix.r" ];
      default = true;
      locations."/" = {
        root = dir;
        extraConfig = ''
          ${listing}
          fancyindex_footer ${pkgs.writeText "flax-zip-footer.html" ''
            <p><a href="?zip">Download as zip</a></p>
            </body>
            </html>
          ''} local;
          # proxy_pass isn't safe inside `if`, return is: 418 goes to @zip
          error_page 418 = @zip;
          if ($args = zip) {
            return 418;
          }
          create_full_put_path on;
        '';
      };
      locations."@zip".proxyPass = "http://127.0.0.1:${toString config.lass.servicePorts.flax-zip}";
      # the root listing without the link and ?zip
      locations."= /" = lib.mkIf (!zipRoot) {
        root = dir;
        extraConfig = listing;
      };
    };
  };

  systemd.services.flax-zip = {
    description = "File lists of ${dir} folders for nginx's mod_zip";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    serviceConfig = {
      ExecStart = "${
        pkgs.writers.writePython3 "flax-zip" { flakeIgnore = [ "E501" ]; } ./flax-zip.py
      } ${toString config.lass.servicePorts.flax-zip} ${dir}";
      DynamicUser = true;
      Restart = "on-failure";
      # read-only everywhere, also in ${dir}
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
      ];
      IPAddressDeny = "any";
      IPAddressAllow = "localhost";
    };
  };

  # the file list flaxget fetches (/index): hourly, and after each import
  # into movies/ or shows/ (flix-index-watch)
  systemd.services.flix-index = {
    wantedBy = [ "multi-user.target" ];
    path = [
      pkgs.coreutils
      pkgs.findutils
    ];
    startAt = "hourly";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writers.writeDash "flix-index" ''
        set -efu
        index(){
          # /var/download churns constantly (download temp files appearing and
          # vanishing), so find can exit non-zero when an entry disappears
          # mid-scan. Ignore that — the entries we did enumerate are still valid
          # — but only replace the live index if we actually produced one.
          find . -type f > "$DIR"/index.tmp || :
          if [ -s "$DIR"/index.tmp ]; then
            mv "$DIR"/index.tmp "$DIR"/index
          fi
        }

        DIR=${dir}
        cd "$DIR"
        index
      '';
    };
  };

  systemd.services.flix-index-watch = {
    description = "Rebuild ${dir}/index after imports into movies/ and shows/";
    wantedBy = [ "multi-user.target" ];
    path = [
      pkgs.inotify-tools
      config.systemd.package
    ];
    # waits for the first change, gives the rest of the import (subtitles,
    # renames) 30 s, then rebuilds; a missing folder ends the loop and
    # systemd retries
    script = ''
      while inotifywait -qq -r -e create,close_write,moved_to,moved_from,delete \
          ${dir}/movies ${dir}/shows; do
        sleep 30
        systemctl start flix-index.service
      done
    '';
    serviceConfig = {
      Restart = "always";
      RestartSec = 10;
    };
  };
}
