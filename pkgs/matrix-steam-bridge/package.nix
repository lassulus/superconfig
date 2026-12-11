{
  lib,
  buildGoModule,
  fetchFromGitHub,
  callPackage,
  versionCheckHook,
}:

# Matrix-Steam puppeting bridge (mautrix-go bridgev2). The Go bridge spawns
# the SteamKit2 service (passthru.steamkit, ./steamkit.nix) from
# steam_bridge_path and talks to it over gRPC at steam_bridge_address.
# Built with goolm (pure-Go olm) like our other bridges instead of the
# insecure libolm.
buildGoModule (finalAttrs: {
  pname = "matrix-steam-bridge";
  version = "1.5.0";

  src = fetchFromGitHub {
    owner = "jasonlaguidice";
    repo = "matrix-steam-bridge";
    tag = "v${finalAttrs.version}";
    hash = "sha256-y7RBcxUceKu+6W3LlyRRGy3ctkhXmV26s+yYkdSB1NI=";
  };

  vendorHash = "sha256-rPr8nQg0JErydlENFE4fUZOb6+xE2LSHJfyBA+s+V3k=";

  tags = [ "goolm" ];

  subPackages = [ "cmd/steam" ];
  ldflags = [
    "-X"
    "main.Tag=v${finalAttrs.version}"
  ];

  doInstallCheck = true;
  nativeInstallCheckInputs = [ versionCheckHook ];

  passthru.steamkit = callPackage ./steamkit.nix { matrix-steam-bridge = finalAttrs.finalPackage; };

  meta = {
    homepage = "https://github.com/jasonlaguidice/matrix-steam-bridge";
    description = "Matrix-Steam puppeting bridge";
    # upstream has no license file
    license = lib.licenses.unfree;
    platforms = lib.platforms.linux;
    mainProgram = "steam";
  };
})
