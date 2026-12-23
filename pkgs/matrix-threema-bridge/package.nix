{
  lib,
  stdenv,
  buildGoModule,
  fetchFromGitea,
  fetchFromGitHub,
  fetchPnpmDeps,
  pnpmConfigHook,
  pnpm_10,
  pnpm_11,
  nodejs_22,
  python3,
  makeWrapper,
  esbuild,
  rustPlatform,
  wasm-bindgen-cli_0_2_114,
  binaryen,
  protobuf,
  lld,
  matrix-sdk-crypto-nodejs,
}:

# Matrix-Threema puppeting bridge. A TypeScript appservice that runs one
# headless Threema Desktop backend per paired account in a forked worker; the
# backend is the vendored threema-desktop source (a git submodule upstream),
# bundled with esbuild into one module that imports the libthreema WASM and
# the native addons argon2 and better-sqlcipher.
#
# No update script: the submodule rev, two pnpm lockfiles (pnpm 10 for the
# bridge, pnpm 11 for threema-desktop), libthreema's Cargo.lock and the
# esbuild version the bridge pins all need updating by hand.
let
  nodejs = nodejs_22;

  # the vendor/threema-desktop submodule of the tag
  threemaDesktop = fetchFromGitHub {
    owner = "threema-ch";
    repo = "threema-desktop";
    rev = "93a6615c5567f0cf8371619dc1a5e888eed1d0b6";
    hash = "sha256-eEYGXD/DRucQbcz0DgmWg/SdKwTdBcGIH0wUtnfeOpA=";
  };

  # what packages/libthreema-wasm resolves to: the build output upstream
  # gitignores (tools/build-wasm.sh --target=web)
  libthreemaWasm = rustPlatform.buildRustPackage {
    pname = "libthreema-wasm";
    version = "0.1.0-unstable-2026-09-14";
    src = threemaDesktop;
    sourceRoot = "${threemaDesktop.name}/packages/libthreema-wasm/libs/libthreema";
    cargoHash = "sha256-s9j88rYsEIls95SG5mlqjmBzr0Lzqdv+ZRvRut2IjCU=";

    # wasm-bindgen-cli must match the wasm-bindgen crate in Cargo.lock
    nativeBuildInputs = [
      wasm-bindgen-cli_0_2_114
      binaryen
      protobuf
      lld
    ];

    buildPhase = ''
      runHook preBuild
      bash tools/build-wasm.sh --target=web --no-container
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      cp -r build/wasm/web $out
      runHook postInstall
    '';
    doCheck = false;
  };

  # the esbuild npm package only accepts a binary of its own version
  esbuild' = esbuild.override {
    buildGoModule =
      args:
      buildGoModule (
        args
        // rec {
          version = "0.28.2";
          src = fetchFromGitHub {
            owner = "evanw";
            repo = "esbuild";
            rev = "v${version}";
            hash = "sha256-I1u+9U5Oj/KzxSjCxwyitwSuDKimatkbC3R2OtaUsfM=";
          };
        }
      );
  };
in
stdenv.mkDerivation (finalAttrs: {
  pname = "matrix-threema-bridge";
  version = "0.6.0";

  src = fetchFromGitea {
    domain = "codeberg.org";
    owner = "bstaeheli";
    repo = "matrix-threema-bridge";
    tag = "v${finalAttrs.version}";
    hash = "sha256-ZGCJdEF2bBI1by9OkkWD5ZzKz1v0IwNZKLDV4bYe38o=";
  };

  postUnpack = ''
    rmdir $sourceRoot/vendor/threema-desktop
    cp -r --no-preserve=mode ${threemaDesktop} $sourceRoot/vendor/threema-desktop
  '';

  patches = [
    # The bridge bundles the threema-desktop backend with esbuild at startup
    # and writes the result into vendor/threema-desktop/apps/desktop (it has
    # to sit there for Node's module resolution), and each worker preflights
    # the vendor tree by bundling it again and importing a probe module
    # written to the same directory. Both fail in the store. The runtime is
    # bundled here instead (for threema.environment = "live", which the
    # bundle bakes in); main.ts hands it to the workers, and a worker given
    # a prebuilt runtime skips the preflight, which installCheckPhase runs.
    ./packaged-runtime-artifact.patch
  ];

  pnpmDeps = fetchPnpmDeps {
    inherit (finalAttrs) pname version src;
    pnpm = pnpm_10;
    fetcherVersion = 5;
    hash = "sha256-Qd4AmuAXYUn9e/cx2p9inyiSRUEJ/8/9S3K9tedqlfk=";
  };

  # only what the desktop app needs at runtime: no electron, vite or tests
  vendorPnpmDeps = fetchPnpmDeps {
    pname = "threema-desktop";
    version = "2.0-beta66";
    src = threemaDesktop;
    pnpm = pnpm_11;
    fetcherVersion = 5;
    pnpmWorkspaces = [ "threema-desktop..." ];
    pnpmInstallFlags = [ "--prod" ];
    # it pins node 22.17.0 with engineStrict
    prePnpmInstall = "export pnpm_config_engine_strict=false";
    hash = "sha256-RYI1Bgn7aTQkgvcQG7eiKOk/dFcrDBMm03jA35rX/sM=";
  };

  nativeBuildInputs = [
    nodejs
    pnpm_10
    pnpmConfigHook
    python3
    makeWrapper
  ];

  env = {
    ESBUILD_BINARY_PATH = lib.getExe esbuild';
    npm_config_nodedir = nodejs;
  };

  buildPhase = ''
    runHook preBuild

    # threema-desktop pins pnpm 11 and node 22.17.0 (engineStrict)
    (
      export PATH=${pnpm_11}/bin:$PATH pnpm_config_engine_strict=false
      pnpmDeps=$vendorPnpmDeps
      pnpmRoot=vendor/threema-desktop
      pnpmWorkspaces=("threema-desktop...")
      pnpmInstallFlags=(--prod)
      pnpmConfigHook
    )

    mkdir -p vendor/threema-desktop/packages/libthreema-wasm/libs/libthreema/build/wasm
    cp -r ${libthreemaWasm} vendor/threema-desktop/packages/libthreema-wasm/libs/libthreema/build/wasm/web

    # the two native addons of the desktop app (sqlcipher and bearssl are
    # vendored source tarballs in better-sqlcipher); keep only the addon
    for addon in argon2 better-sqlcipher; do
      dir=$(realpath vendor/threema-desktop/apps/desktop/node_modules/$addon)
      chmod -R u+w $dir
      # npm's node-gyp: nixpkgs' forces the headers of its own nodejs, and
      # better-sqlcipher uses the V8 API, not N-API
      (cd $dir && node ${nodejs}/lib/node_modules/npm/node_modules/node-gyp/bin/node-gyp.js rebuild --release -j $NIX_BUILD_CORES)
      mv $dir/build/Release/*.node .
      rm -r $dir/build
      mkdir -p $dir/build/Release
      mv *.node $dir/build/Release
    done

    pnpm --filter @matrix-threema-bridge/bridge build

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    # the bridge without its dev dependencies
    rm -r node_modules apps/bridge/node_modules
    pnpm install --offline --prod --ignore-scripts --frozen-lockfile --store-dir "$STORE_PATH"

    # Loaded by matrix-bot-sdk at import time, even though the bridge has no
    # encryption; nixpkgs' source build instead of the binary its postinstall
    # downloads. 0.7.0 for 0.4.0, the bridge never calls it.
    crypto=$(realpath node_modules/.pnpm/@matrix-org+matrix-sdk-crypto-nodejs@0.4.0/node_modules/@matrix-org/matrix-sdk-crypto-nodejs)
    rm -r $crypto
    cp -r ${matrix-sdk-crypto-nodejs}/lib/node_modules/@matrix-org/matrix-sdk-crypto-nodejs $crypto

    root=$out/lib/matrix-threema-bridge
    mkdir -p $root/apps/bridge
    cp -r package.json node_modules vendor $root
    cp -r apps/bridge/{package.json,node_modules,dist} $root/apps/bridge

    node --input-type=module -e "
      import { prebuildHeadlessRuntimeArtifact } from '$root/apps/bridge/dist/threema/HeadlessThreemaBackendHost.js';
      console.log('runtime bundled to', await prebuildHeadlessRuntimeArtifact({ environment: 'live' }));
    "

    # Prebuilt binaries from npm in both dependency trees: esbuild (bundling
    # uses ESBUILD_BINARY_PATH), and turbo, rollup and lightningcss, which the
    # bridge never runs. Only the addons from source stay.
    find $root -type f -print0 | while IFS= read -r -d "" f; do
      if isELF "$f"; then
        case "$f" in
          */argon2.node | */better_sqlcipher.node | */matrix-sdk-crypto.linux-x64-gnu.node) ;;
          *) rm "$f" ;;
        esac
      fi
    done
    find $root -xtype l -delete

    makeWrapper ${lib.getExe nodejs} $out/bin/matrix-threema-bridge \
      --add-flags $root/apps/bridge/dist/main.js \
      --set-default NODE_ENV production \
      --set-default BRIDGE_VERSION ${finalAttrs.version} \
      --set BRIDGE_PACKAGED_RUNTIME_ARTIFACT_LIVE $root/vendor/threema-desktop/apps/desktop/.matrix-threema-bridge-runtime-prebuilt/headless-backend-runtime.mjs

    runHook postInstall
  '';

  # with the node of the wrapper: the preflight the workers skip, the native
  # addons and the prebuilt runtime
  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck

    root=$out/lib/matrix-threema-bridge
    profile=$(mktemp -d)
    ${lib.getExe nodejs} --input-type=module -e "
      import { createRequire } from 'node:module';
      import { HeadlessThreemaBackendHost } from '$root/apps/bridge/dist/threema/HeadlessThreemaBackendHost.js';

      const report = await new HeadlessThreemaBackendHost({ environment: 'live' }).preflight({ profileDir: '$profile' });
      if (!report.ready) throw new Error('preflight: ' + JSON.stringify(report.blockers));

      const require = createRequire('$root/vendor/threema-desktop/apps/desktop/package.json');
      require('argon2');
      const Database = require('better-sqlcipher');
      new Database(':memory:').close();

      const runtime = await import('$root/vendor/threema-desktop/apps/desktop/.matrix-threema-bridge-runtime-prebuilt/headless-backend-runtime.mjs');
      for (const name of ['loadExistingIdentityWithHeadlessBackend', 'startPairingWithHeadlessBackend']) {
        if (typeof runtime[name] !== 'function') throw new Error('runtime lacks ' + name);
      }
      console.log('preflight, argon2, better-sqlcipher and the runtime load');
    "
    # nothing may be left behind in the tree by the preflight probes
    [ -z "$(find $root/vendor/threema-desktop/apps/desktop -maxdepth 1 -name '.matrix-threema-bridge-*' ! -name '*-prebuilt')" ]

    runHook postInstallCheck
  '';

  meta = {
    description = "Matrix-Threema puppeting bridge, a linked Threema Desktop device";
    homepage = "https://codeberg.org/bstaeheli/matrix-threema-bridge";
    license = lib.licenses.agpl3Plus;
    mainProgram = "matrix-threema-bridge";
    platforms = [ "x86_64-linux" ];
  };
})
