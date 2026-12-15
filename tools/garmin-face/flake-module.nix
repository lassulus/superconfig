{ ... }:
{
  perSystem =
    { pkgs, ... }:
    {
      # nix run .#garmin-face-build -- --help: the watch face for lass's
      # Descent Mk3i (machines/coaxmetal/watch-context.nix serves its data),
      # the lights app with its glance (lights/) and our build of
      # GarminHomeAssistant, which the face opens at gg23.
      # An app, not a package or check: CI and the machines never build it,
      # and the unfree SDK it downloads at run time never enters the store.
      apps.garmin-face-build = {
        type = "app";
        meta.description = "Build the Garmin watch face, lights app and GarminHomeAssistant";
        program = pkgs.lib.getExe (
          pkgs.writeShellApplication {
            name = "garmin-face-build";
            runtimeInputs = [
              pkgs.coreutils
              pkgs.curl
              pkgs.gnugrep
              pkgs.gnused
              pkgs.jdk21
              pkgs.perl
              pkgs.unzip
            ];
            runtimeEnv = {
              FACE_SRC = ./face;
              LIGHTS_SRC = ./lights;
              # v3.20, the first release that publishes the complication
              # (v3.19) and builds with SDK 9
              HA_SRC = pkgs.fetchFromGitHub {
                owner = "house-of-abbey";
                repo = "GarminHomeAssistant";
                rev = "f2d5931822b1b3289cd63ed33cf85a725ccae421";
                hash = "sha256-yMW7we8Xjfm4HP39CLj5fmFDD8z3WLv9FiMqo3GhEDM=";
              };
              HA_JUNGLE = ./home-assistant.jungle;
              HA_APP_ID = "33cd576f-5e69-480c-8195-04311a06cfaa";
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
