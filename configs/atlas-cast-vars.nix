{ lib, ... }:
{
  # Bearer token of atlas-cast-control, the livestream switch on atlas
  # (machines/atlas/cast.nix). Shared: atlas checks it, Home Assistant on
  # acheron (configs/hass/atlas-cast.nix) sends it; hass.env puts it into
  # the container's environment. Both machines import this file so the
  # shared secret definition stays identical.
  secrets.store.atlas-cast-control = {
    backend = "pass-shared";
    files.token = { };
    files."hass.env" = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "atlas-cast-control";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.openssl
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            openssl rand -hex 32 | tr -d '\n' > "$out/token"
            printf 'ATLAS_CAST_AUTHORIZATION=Bearer %s\n' "$(cat "$out/token")" > "$out/hass.env"
          '';
        }
      );
  };
}
