{ pkgs, ... }:
# Private CA of the build farm. Shared, so every machine importing this sees
# the same CA; clan requires a shared generator to be defined identically on
# all machines. Nothing is deployed from here: the per-machine generators
# (node.nix, scheduler.nix, client.nix) depend on it and issue their
# certificates with common.nix's `issue`. Their certificates are not secret,
# but as secret files their paths are known before `clan vars generate` ran,
# so the machines evaluate until then.
{
  clan.core.vars.generators.nix-farm-ca = {
    share = true;
    files."ca.key".deploy = false;
    files."ca.crt".deploy = false;
    runtimeInputs = [ pkgs.openssl ];
    script = ''
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -keyout "$out/ca.key" -out "$out/ca.crt" -days 3650 \
        -subj "/CN=nix-farm-ca" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "keyUsage=critical,keyCertSign,cRLSign"
    '';
  };
}
