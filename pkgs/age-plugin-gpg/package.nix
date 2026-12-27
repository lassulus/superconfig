{
  lib,
  rustPlatform,
  fetchFromGitHub,
  pkg-config,
  nettle_3,
  nix-update-script,
}:
rustPlatform.buildRustPackage (finalAttrs: {
  pname = "age-plugin-gpg";
  version = "0.1.0";

  src = fetchFromGitHub {
    owner = "CertainLach";
    repo = "age-plugin-gpg";
    rev = "v${finalAttrs.version}";
    hash = "sha256-HfCl+YAjKPNFtLAHjNyjlHhRxD85qZLWsfKzqORtj5U=";
  };

  # Encrypt to keys that are only in the gpg keyring (no secret key or
  # smartcard stub in gpg-agent), e.g. on hosts generating clan vars.
  patches = [ ./keyring-fallback.patch ];

  # cargo update -p nettle-sys --precise 2.3.2: 2.3.1's bindgen 0.70 writes
  # wrong struct sizes with the clang 23 of nixpkgs. Upstream master has it
  # too (a72fee4b); drop with the next release.
  cargoPatches = [ ./nettle-sys-2.3.2.patch ];

  # not cargoLock.lockFile from src: reading it is import from derivation
  cargoHash = "sha256-V3uG1S3OyNoOFwEOH0ae/LLC8tWuOoJ6g4Ooh+HIjrU=";

  nativeBuildInputs = [
    pkg-config
    rustPlatform.bindgenHook
  ];

  # nettle-sys 2.x wants nettle/pgp.h, gone in nettle 4 (nixpkgs' sequoia-sq
  # uses nettle_3 as well)
  buildInputs = [ nettle_3 ];

  passthru.updateScript = nix-update-script { extraArgs = [ "--flake" ]; };

  meta = {
    description = "Age plugin utilizing gpg-agent & keygrips as recipients/identities";
    homepage = "https://github.com/CertainLach/age-plugin-gpg";
    license = lib.licenses.mit;
    mainProgram = "age-plugin-gpg";
    platforms = lib.platforms.unix;
    maintainers = [ ];
  };
})
