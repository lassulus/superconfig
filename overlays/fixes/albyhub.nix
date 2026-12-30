# albyhub (wallet.lassul.us) 1.23.0 doesn't build on nixos-unstable:
# - bark-ffi-go links against sqlite without having it in buildInputs, fixed
#   in nixpkgs#590910 (open), which updates albyhub to 1.24.8.
# - its grpc-go doesn't compile with Go 1.27, the default; gets 1.26.
_final: prev: {
  albyhub =
    assert prev.lib.assertMsg (prev.albyhub.version == "1.23.0")
      "nixpkgs has albyhub ${prev.albyhub.version}; check that it builds and drop overlays/fixes/albyhub.nix";
    prev.albyhub.override {
      buildGoModule = prev.buildGo126Module;
      callPackage =
        path: args:
        let
          package = prev.callPackage path args;
        in
        if package.pname == "bark-ffi-go" then
          package.overrideAttrs (old: {
            buildInputs = (old.buildInputs or [ ]) ++ [ prev.sqlite ];
          })
        else
          package;
    };
}
