{ ... }:
{
  perSystem =
    { pkgs, ... }:
    {
      # nix run .#garmin-face-build -- --help: the watch face for lass's
      # Descent Mk3i (machines/coaxmetal/watch-context.nix serves its data).
      # An app, not a package or check: CI and the machines never build it,
      # and the unfree SDK it downloads at run time never enters the store.
      apps.garmin-face-build = {
        type = "app";
        meta.description = "Build the Garmin watch face";
        program = pkgs.lib.getExe (
          pkgs.writeShellApplication {
            name = "garmin-face-build";
            runtimeInputs = [
              pkgs.coreutils
              pkgs.curl
              pkgs.gnused
              pkgs.jdk21
              pkgs.unzip
            ];
            runtimeEnv = {
              FACE_SRC = ./face;
              DEVICES = "descentmk343mm descentmk351mm";
              SDK_VERSION = "9.3.1";
              SDK_URL = "https://developer.garmin.com/downloads/connect-iq/sdks/connectiq-sdk-lin-9.3.1-2026-12-07-7ab200325.zip";
              SDK_SHA256 = "3547bb543c276a1bdf9a5c28638ebec83cb473cd92174994c2e08297882488f4";
              # the SDK rasterizes SVG resources with text through AWT
              FONTCONFIG_FILE = pkgs.makeFontsConf { fontDirectories = [ pkgs.dejavu_fonts ]; };
            };
            text = builtins.readFile ./build.sh;
          }
        );
      };
    };
}
