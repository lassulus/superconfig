# Build farm: nix-grpc-store (https://github.com/Mic92/nix-grpc-store, see
# its docs/farm.md). Values shared by its parts, which run on different
# machines and so cannot read each other's config:
#
# - scheduler.nix (neoprism): nix-grpc-daemon with only the scheduler role,
#   its lock in niks3's database (configs/nix-cache.nix), and envoy in front
#   of the farm, public at farm.lassul.us.
# - builder.nix: nix-grpc-daemon with only the builder role, reached by envoy
#   over retiolum, on NixOS at the lowest CPU and IO priority. Publishes
#   every output to cache.lassul.us through niks3. Offers the scheduler its
#   nix.settings.system-features: NixOS VM tests (kvm, nixos-test) go only to
#   builders that list them, i.e. all but those with no-vm-tests.nix.
#   builder-darwin.nix: the same on nix-darwin. pause.nix (option
#   lass.nix-farm.pauseWhileStreaming): no builds while Sunshine streams.
# - client.nix: the farm in nix.buildMachines, with a client certificate.
# - ca.nix: the farm's private CA, node.nix: what scheduler and builders
#   share.
# - test.nix: NixOS test of these modules (checks.x86_64-linux.nix-farm).
#
# CI (.github/workflows/ci.yml) builds the machines and the checks with
# `nix build --store grpc://farm.lassul.us:50051` and the job's GitHub OIDC
# token (node.nix).
{
  # envoy on the scheduler machine, public
  domain = "farm.lassul.us";
  port = 50051;
  # nix-grpc-daemon of the scheduler and the builders, retiolum only
  nodePort = 50052;
  scheduler = "neoprism";
  # what the builders build for, a worker cluster each in envoy: the first is
  # envoy's default for requests without a system; aarch64-darwin and
  # aarch64-linux (its nix.linux-builder) come from hephaestus
  systems = [
    "x86_64-linux"
    "aarch64-linux"
    "aarch64-darwin"
  ];
  # where the builders publish their outputs (configs/nix-cache.nix)
  niks3Url = "https://niks3.lassul.us";
  cacheUrl = "https://cache.lassul.us";

  # systemd priority of what the farm runs on the NixOS builders (desktops):
  # builder.nix, tribuchet-worker.nix
  lowest = {
    Nice = 19;
    CPUWeight = 1;
    IOWeight = 1;
  };

  # Script lines of a generator that depends on nix-farm-ca
  # (ca.nix): writes $out/<name>.key and $out/<name>.crt, a certificate for
  # the common name `cn` signed by the farm CA.
  issue =
    {
      name,
      cn,
      san ? null,
      usage,
    }:
    ''
      openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -keyout "$out/${name}.key" -out ${name}.csr -subj "/CN=${cn}"
      {
        echo "basicConstraints=critical,CA:FALSE"
        echo "keyUsage=critical,digitalSignature"
        echo "extendedKeyUsage=${usage}"
        ${if san == null then "" else ''echo "subjectAltName=${san}"''}
      } > ${name}.ext
      openssl x509 -req -in ${name}.csr \
        -CA "$in/nix-farm-ca/ca.crt" -CAkey "$in/nix-farm-ca/ca.key" \
        -set_serial "0x$(openssl rand -hex 16)" -days 3650 \
        -extfile ${name}.ext -out "$out/${name}.crt"
    '';
}
