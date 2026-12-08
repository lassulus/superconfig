# niks3-server of the niks3 flake input (configs/nix-cache.nix), as its NixOS
# module builds it by default, with security fixes.
{
  callPackage,
  lib,
  niks3-src,
}:
let
  niks3-server = callPackage "${niks3-src}/nix/packages/niks3-server.nix" { };
in
# CVE-2026-116587 (go-jose < 4.1.6): a JWS whose header embeds a JWK with a
# crafted RSA private key burns CPU in rsa.PrivateKey.Validate during
# ParseSigned, before algorithm or signature are checked; niks3.lassul.us
# verifies the CI's GitHub OIDC tokens with it. go-jose 4.1.6 in go.mod.
assert lib.assertMsg (niks3-server.version == "1.16.1")
  "niks3-server is now ${niks3-server.version}; check its go.mod for go-jose >= 4.1.6 and drop or update pkgs/niks3-server";
niks3-server.overrideAttrs (old: {
  postPatch = (old.postPatch or "") + ''
    substituteInPlace go.mod \
      --replace-fail "github.com/go-jose/go-jose/v4 v4.1.5" "github.com/go-jose/go-jose/v4 v4.1.6"
    printf '%s\n' \
      "github.com/go-jose/go-jose/v4 v4.1.6 h1:sNRkftxFJxwsILiQukqp5z83QBSmntVwmgRY7AqBDO4=" \
      "github.com/go-jose/go-jose/v4 v4.1.6/go.mod h1:x4oUasVrzR7071A4TnHLGSPpNOm2a21K9Kf04k1rs08=" \
      >> go.sum
  '';
  vendorHash = "sha256-YNNemMmCgGUOkbWvcL0v+SFEYHBWhoF15KxNjHooXnE=";
})
