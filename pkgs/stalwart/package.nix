# Stalwart 1.2.3 (nixpkgs has 1.2.0) with the spam filter rules 3.0.5, which
# 1.2.2 asks for (its new QR code tags). Only the RocksDB store that
# configs/stalwart uses: nixpkgs' list of stores no longer builds on 1.2.3
# (its `foundationdb` feature refers to a store feature that is gone).
{
  stalwart_1,
  fetchFromGitHub,
  rustPlatform,
}:
let
  version = "1.2.3";
in
stalwart_1.overrideAttrs (
  finalAttrs: old: {
    inherit version;
    src = fetchFromGitHub {
      owner = "stalwartlabs";
      repo = "stalwart";
      tag = "v${version}";
      hash = "sha256-ulcY/6s7FC07bcAGhHRRquGmuh8Kbt8obEng/jJctfE=";
    };
    cargoDeps = rustPlatform.fetchCargoVendor {
      inherit (finalAttrs) pname version src;
      hash = "sha256-/x+DppoqNjKG2lUXRumUHYwcbfsx9Nbe1A97wc1TFv4=";
    };
    # what buildRustPackage makes of buildFeatures
    cargoBuildFeatures = [ "rocks" ];
    passthru = old.passthru // {
      spam-filter = old.passthru.spam-filter.overrideAttrs rec {
        version = "3.0.5";
        src = fetchFromGitHub {
          owner = "stalwartlabs";
          repo = "spam-filter";
          tag = "v${version}";
          hash = "sha256-uIcO0VX1c0UfKlqk0Q4dUpm+RIaYcr1xpPSx7SQZcIY=";
        };
      };
    };
  }
)
