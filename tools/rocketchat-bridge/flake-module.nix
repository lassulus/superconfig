{ ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    {
      # Matrix-Rocket.Chat puppeting bridge on mautrix-go's bridgev2
      # (configs/services/matrix/bridges/rocketchat-bridge.nix).
      packages.rocketchat-bridge = pkgs.buildGoModule {
        pname = "rocketchat-bridge";
        version = "0.1.0";
        src = lib.fileset.toSource {
          root = ./.;
          fileset = lib.fileset.fileFilter (
            f:
            f.hasExt "go"
            || f.hasExt "yaml"
            || f.name == "emoji.json"
            || f.name == "go.mod"
            || f.name == "go.sum"
          ) ./.;
        };
        vendorHash = "sha256-UMFNqPn0oxUPbi8vyqORbowPf+OpiXkOWkUdPc6MeBg=";
        # pure-Go olm like the other bridges instead of the insecure libolm
        tags = [ "goolm" ];
        meta = {
          description = "Matrix-Rocket.Chat puppeting bridge";
          mainProgram = "rocketchat-bridge";
          platforms = lib.platforms.linux;
        };
      };
    };
}
