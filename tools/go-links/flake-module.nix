{ self, ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    {
      # go.r: named redirects anyone on retiolum can add (configs/go.nix).
      packages.go-links = pkgs.buildGoModule {
        pname = "go-links";
        version = "0.1.0";
        src = lib.fileset.toSource {
          root = ./.;
          fileset = lib.fileset.fileFilter (f: f.hasExt "go" || f.name == "go.mod") ./.;
        };
        vendorHash = null;
        env.CGO_ENABLED = 0;
        meta = {
          mainProgram = "go-links";
          platforms = lib.platforms.linux;
        };
      };

      checks = lib.optionalAttrs pkgs.stdenv.hostPlatform.isx86_64 {
        go-links = import ./test.nix { inherit self pkgs; };
      };
    };
}
