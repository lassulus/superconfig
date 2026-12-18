{ ... }:
{
  perSystem =
    {
      lib,
      pkgs,
      inputs',
      ...
    }:
    {
      packages =
        let
          # pkgs.callPackage plus llm-agents, for packages that patch one of
          # its agents (pkgs.orca is the GNOME screen reader, not this one).
          # buildGoModule: Go 1.27.5 for the Go servers (zitadel, timeful,
          # jitsi-go-openid), overlays/security/cve-2026-97048.nix; drop
          # with it.
          callPackage = pkgs.newScope {
            llm-agents = inputs'.llm-agents.packages;
            buildGoModule = pkgs.buildGoModuleCVE202697048;
          };

          allPackages = lib.packagesFromDirectoryRecursive {
            inherit callPackage;
            directory = ./.;
          };
        in
        # Packages for other platforms are left out via meta.platforms, so a
        # package's meta must evaluate on every system, also on the ones it
        # does not support; a package that throws breaks the evaluation.
        lib.filterAttrs (
          name: pkg: name != "flake-module" && lib.meta.availableOn pkgs.stdenv.hostPlatform pkg
        ) allPackages;
    };
}
