{ lib, ... }:
# Private CA of the build farm. Shared (pass-shared), so every machine
# importing this sees the same CA; barnacle defines the same generator as a
# clan var (machines/barnacle/nix-farm-client.nix). Nothing is deployed from
# here: the per-machine secrets (node.nix, scheduler.nix, client.nix)
# depend on it and issue their certificates with common.nix's `issue`.
{
  secrets.store.nix-farm-ca = {
    backend = "pass-shared";
    files."ca.key".deploy = false;
    files."ca.crt".deploy = false;
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "nix-farm-ca";
          runtimeInputs = [ pkgs.openssl ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
              -keyout "$out/ca.key" -out "$out/ca.crt" -days 3650 \
              -subj "/CN=nix-farm-ca" \
              -addext "basicConstraints=critical,CA:TRUE" \
              -addext "keyUsage=critical,keyCertSign,cRLSign"
          '';
        }
      );
  };
}
