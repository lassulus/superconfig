{ ... }:
{
  perSystem =
    { pkgs, ... }:
    {
      packages.label =
        (pkgs.writeShellApplication {
          name = "label";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.gnugrep
            pkgs.imagemagick
            pkgs.qrencode
            pkgs.socat
            pkgs.util-linux # getopt
          ];
          runtimeEnv.LABEL_FONT = "${pkgs.dejavu_fonts}/share/fonts/truetype/DejaVuSans-Bold.ttf";
          text = builtins.readFile ./label.sh;
        }).overrideAttrs
          { passthru.usage = builtins.readFile ./usage.kdl; };
    };
}
