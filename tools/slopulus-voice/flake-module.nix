{
  perSystem =
    { pkgs, ... }:
    let
      # websockets: the sideband into a call's Live session.
      python = pkgs.python3.withPackages (ps: [ ps.websockets ]);
      icon = pkgs.runCommand "slopulus-voice-icon" { nativeBuildInputs = [ pkgs.imagemagick ]; } ''
        mkdir $out
        for size in 192 512; do
          magick -size 512x512 xc:'#111' -fill '#4fb477' -draw 'circle 256,256 256,128' \
            -resize ''${size}x$size -strip -define png:exclude-chunks=date,time \
            $out/icon-$size.png
        done
      '';
      static = pkgs.runCommand "slopulus-voice-static" { } ''
        cp -r ${./static} $out
        chmod u+w $out
        cp ${icon}/*.png $out/
      '';
    in
    {
      # Full-duplex voice conversations with slopulus: gpt-live-1.1 in the
      # browser, delegating real work to the Hermes API server.
      packages.slopulus-voice =
        (pkgs.writeShellApplication {
          name = "slopulus-voice";
          # A later --config on the command line overrides the packaged one.
          text = ''
            export SLOPULUS_VOICE_STATIC=${static}
            exec ${python}/bin/python3 ${./slopulus_voice.py} --config ${./config.json} "$@"
          '';
        }).overrideAttrs
          { passthru.usage = builtins.readFile ./usage.kdl; };

      # Tasks of a call against a fake Hermes API server and a fake sideband:
      # parallel runs, stopping one task, the task list, Matrix threads,
      # hang-up, list mode, background results spoken in the call.
      checks.slopulus-voice = pkgs.runCommand "slopulus-voice-test" { nativeBuildInputs = [ python ]; } ''
        cp ${./slopulus_voice.py} slopulus_voice.py
        cp ${./test_slopulus_voice.py} test_slopulus_voice.py
        python3 -m unittest test_slopulus_voice 2>&1
        touch $out
      '';
    };
}
