# yellow's download dir as a listing (fancyindex) on yellow.r, public on
# flax.lassul.us (proxy.nix on neoprism). Every folder page links
# <folder>/?zip (a relative "?zip" link points at the page's own folder):
# flax-zip (./flax-zip.py) answers it with the file list, from which mod_zip
# streams the folder as an uncompressed zip. Tested in ./download-test.nix.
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
          if ($args = zip) {
            proxy_pass http://127.0.0.1:${toString config.lass.servicePorts.flax-zip};
          }
          create_full_put_path on;
        '';
      };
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
}
