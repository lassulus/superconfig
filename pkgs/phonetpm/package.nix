{
  lib,
  rustPlatform,
  aws-lc,
  pkg-config,
  fetchFromGitHub,
  nix-update-script,
}:

rustPlatform.buildRustPackage rec {
  pname = "phonetpm";
  version = "0.5.0";

  src = fetchFromGitHub {
    owner = "Lassulus";
    repo = "phonetpm";
    tag = "v${version}";
    hash = "sha256-F/CX4xcuge32pPGZ66f3Y+ybOZyDBI3J7Ha/+uitl2o=";
  };

  cargoHash = "sha256-z5M3DOaNmpDjqomTJTiuAGfdeHqZPgGYMyjIjiFxOjw=";

  nativeBuildInputs = [ pkg-config ];
  buildInputs = [ aws-lc ];

  # Host side only: `phonetpm` (daemon/pair/keys) and `age-plugin-phone`.
  # The workspace also holds the Android core (uniffi cdylib), not needed here.
  cargoBuildFlags = [
    "-p"
    "phonetpm"
  ];
  cargoTestFlags = cargoBuildFlags;

  passthru.updateScript = nix-update-script {
    extraArgs = [
      "--flake"
      "--system"
      "x86_64-linux"
    ];
  };

  meta = {
    description = "Android phone as a biometric ssh-agent and age backend over iroh";
    homepage = "https://github.com/Lassulus/phonetpm";
    license = lib.licenses.mit;
    mainProgram = "phonetpm";
    platforms = lib.platforms.linux ++ lib.platforms.darwin;
  };
}
