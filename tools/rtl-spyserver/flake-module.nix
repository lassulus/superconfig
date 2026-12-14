{ ... }:
{
  perSystem =
    { pkgs, ... }:
    {
      # SpyServer protocol server for the RTL-SDR stick on stapi: several
      # SDR++/SDR# clients at once, each with its own slice of the band
      packages.rtl-spyserver = pkgs.rustPlatform.buildRustPackage {
        pname = "rtl-spyserver";
        version = "0.1.0";
        src = pkgs.lib.fileset.toSource {
          root = ./.;
          fileset = pkgs.lib.fileset.unions [
            ./Cargo.toml
            ./Cargo.lock
            ./src
            ./tests
          ];
        };
        cargoLock.lockFile = ./Cargo.lock;
        # rtl-sdr-blog drives the RTL-SDR Blog V4 (and older sticks)
        buildInputs = [ pkgs.rtl-sdr-blog ];
        meta = {
          description = "SpyServer protocol server for RTL-SDR sticks, one slice per client";
          license = pkgs.lib.licenses.mit;
          mainProgram = "rtl-spyserver";
          platforms = pkgs.lib.platforms.linux;
        };
      };
    };
}
