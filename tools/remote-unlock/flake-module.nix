{ self, ... }:
{
  perSystem =
    { pkgs, system, ... }:
    {
      packages.remote-unlock =
        (pkgs.callPackage ./package.nix { inherit (self.packages.${system}) pass; }).overrideAttrs
          { passthru.usage = builtins.readFile ./usage.kdl; };
    };
}
