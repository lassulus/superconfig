{ ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    {
      # Matrix bridge that uses a Mastodon account through the client API, on
      # mautrix-go's bridgev2 (configs/services/matrix/bridges/mastodon-bridge.nix).
      packages.mastodon-bridge = pkgs.buildGoModule {
        pname = "mastodon-bridge";
        version = "0.1.0";
        src = lib.fileset.toSource {
          root = ./.;
          fileset = lib.fileset.fileFilter (f: f.hasExt "go" || f.name == "go.mod" || f.name == "go.sum") ./.;
        };
        vendorHash = "sha256-WxT+zodvxMH2Z1O13DjMG50aFNNQQADt3PeXYVD0/G8=";
        # pure-Go olm like the other bridges instead of the insecure libolm
        tags = [ "goolm" ];
        meta = {
          description = "Matrix bridge for Mastodon accounts";
          mainProgram = "mastodon-bridge";
          platforms = lib.platforms.linux;
        };
      };
    };
}
