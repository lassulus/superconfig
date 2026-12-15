{ ... }:
{
  perSystem =
    { pkgs, ... }:
    let
      python = pkgs.python3.withPackages (ps: [
        ps.icalendar
        ps.recurring-ical-events
      ]);
    in
    {
      # Context of the Garmin watch face (tools/garmin-face): location mode,
      # Vorlauf, c-base events, gg23 lights (machines/coaxmetal/watch-context.nix).
      packages.watch-context =
        (pkgs.writeShellApplication {
          name = "watch-context";
          text = ''
            exec ${python}/bin/python3 ${./watch_context.py} "$@"
          '';
        }).overrideAttrs
          { passthru.usage = builtins.readFile ./usage.kdl; };

      # Every mode, the boiler threshold, failing and stale upstreams and the
      # token check against recorded upstream responses (fixtures/).
      checks.watch-context = pkgs.runCommand "watch-context-test" { nativeBuildInputs = [ python ]; } ''
        cp -r ${./fixtures} fixtures
        cp ${./watch_context.py} watch_context.py
        cp ${./test_watch_context.py} test_watch_context.py
        python3 -m unittest test_watch_context 2>&1
        touch $out
      '';
    };
}
