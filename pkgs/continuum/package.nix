{
  lib,
  rustPlatform,
  fetchgit,
  fetchurl,
  pkg-config,
  openssl,
  zstd,
  sqlite,
  openssh,
}:
rustPlatform.buildRustPackage {
  pname = "continuum";
  version = "1.0.0-unstable-2026-12-09";

  src = fetchgit {
    url = "https://cgit.krebsco.de/continuum";
    rev = "3c3e9b0c0d004735bb999c5569124f765538a96f";
    hash = "sha256-z/hDUUMEz2O65brMvr312oplS2HgKI3oTZvA4Cv2xK0=";
  };

  # upstream has no Cargo.lock; update.sh writes it and the hashes of the git
  # dependencies in it (upstream's [patch.crates-io])
  cargoLock = {
    lockFile = ./Cargo.lock;
    outputHashes = {
      "libp2p-stream-0.5.0-alpha" = "sha256-FekUGLrNqjSG+95MrEaO0n/USQIofY9ChgUS2nP6T7M=";
    };
  };
  postPatch = ''
    cp ${./Cargo.lock} Cargo.lock
  '';

  # arti (the tor feature) links openssl, sqlite and zstd
  nativeBuildInputs = [ pkg-config ];
  buildInputs = [
    openssl
    sqlite
    zstd
  ];

  # the key tests sign through ssh-agent and check with ssh-keygen, and fail without them
  nativeCheckInputs = [ openssh ];

  buildNoDefaultFeatures = true;
  buildFeatures = [
    "tor"
    "federation"
    "dashboard"
    # /swagger-ui, built in by default until upstream made it a feature
    "swagger-ui"
  ];

  # utoipa-swagger-ui downloads the Swagger UI in its build script otherwise
  env.SWAGGER_UI_DOWNLOAD_URL = "file://${
    fetchurl {
      url = "https://github.com/swagger-api/swagger-ui/archive/refs/tags/v5.32.6.zip";
      hash = "sha256-s8B+CRVZtZqDP2ZUfrH8GPKJb5bj8flT4vHvsyiqM5Q=";
    }
  }";

  # the simulations run whole swarms in real time; the sim link test gives
  # delivery a 30 ms real-time window, which a loaded builder misses (failed
  # once on the aarch64 builder with "left: [] right: [\"b\"]")
  checkFlags = [
    "--skip"
    "simtest"
    "--skip"
    "transport::sim::tests::a_link_overrides_the_default_in_one_direction"
  ];

  # All tests are unit tests in the lib; the bins have none and the only doc
  # block is JSON. Without --lib, cargo test compiles the lib a second time
  # (for the bins) next to the lib test, two big rustc at once, which runs
  # the 6 GiB aarch64 builder out of memory (rustc killed by a signal).
  cargoTestFlags = [ "--lib" ];

  # the test build reruns that build script, which copies the zip over its read-only copy
  preCheck = ''
    find target -path '*utoipa-swagger-ui*' -name '*.zip' -exec chmod u+w {} +
  '';

  passthru.updateScript = ./update.sh;

  meta = {
    description = "Replicated Automerge document over P2P transports, with federations of parties";
    homepage = "https://cgit.krebsco.de/continuum";
    platforms = lib.platforms.linux;
    mainProgram = "continuum";
  };
}
