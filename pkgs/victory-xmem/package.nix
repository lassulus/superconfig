{
  lib,
  stdenv,
  config,
  fetchFromGitHub,
  fetchFromGitLab,
  fetchurl,
  runCommand,
  makeWrapper,
  autoPatchelfHook,
  zlib,
  rustPlatform,
  llvmPackages,
  windows,
  meson,
  ninja,
  pkg-config,
  python3,
  glslang,
  wayland-scanner,
  flex,
  bison,
  libdrm,
  expat,
  zstd,
  elfutils,
  libdisplay-info,
  wayland,
  wayland-protocols,
  libx11,
  libxcb,
  libxext,
  libxfixes,
  libxrandr,
  libxrender,
  libxshmfence,
  libxxf86vm,
  xorgproto,
  vkd3d-proton,
  unzip,
  xz,
  proton-ge-bin,
  steam,
  coreutils,
  gawk,
  gnugrep,
  gnused,
  libnotify,
  procps,
  pulseaudio,
  systemd,
  util-linux,
  nix-update-script,
}:

# VIctory-xmem built the way its setup.sh and build.sh do it, with the
# deps/ and target/ folders its scripts expect in the store and all
# writable state (run.conf, Wine prefix, caches, saves) in
# $XDG_DATA_HOME/victory-xmem. The scripts run in Steam's FHS, as Proton's
# Wine needs one.
stdenv.mkDerivation (finalAttrs: {
  pname = "victory-xmem";
  version = "xmemlauncher-latest-unstable-2026-12-13";

  src = fetchFromGitHub {
    owner = "lobomfz";
    repo = "VIctory-xmem";
    rev = "267a2c308d8af50cf726f8e0c07aa737beaf7df1";
    hash = "sha256-aDDLJTQy3IsLNMmiK8yb3QIFw5LCFfrP99mJPZhxCII=";
  };

  cargoDeps = rustPlatform.fetchCargoVendor {
    inherit (finalAttrs) src;
    hash = "sha256-gRbJqQNmjJU+QJTPuo52G3zW9zulLJpdRSvIab6Jvu0=";
  };

  nativeBuildInputs = [
    finalAttrs.passthru.rust
    rustPlatform.cargoSetupHook
    llvmPackages.clang-unwrapped
    llvmPackages.lld
    llvmPackages.llvm
    makeWrapper
    unzip
  ];

  # build.sh's environment
  env = {
    VICTORY_BUILD = lib.substring 0 7 finalAttrs.src.rev;
    CARGO_BUILD_TARGET = "x86_64-pc-windows-msvc";
    CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER = "lld-link";
    CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_RUSTFLAGS = "-C target-cpu=x86-64-v3 -Clink-arg=/winsysroot:${finalAttrs.passthru.msvc}";
    CC_x86_64_pc_windows_msvc = "clang-cl";
    CXX_x86_64_pc_windows_msvc = "clang-cl";
    AR_x86_64_pc_windows_msvc = "llvm-lib";
    CFLAGS_x86_64_pc_windows_msvc = "--target=x86_64-pc-windows-msvc -Wno-unused-command-line-argument -fuse-ld=lld-link -winsysroot ${finalAttrs.passthru.msvc}";
    CXXFLAGS_x86_64_pc_windows_msvc = finalAttrs.env.CFLAGS_x86_64_pc_windows_msvc;
  };

  # State in $XDG_DATA_HOME/victory-xmem instead of the checkout's local/ and
  # run.conf; the background warm pass after play gets the game folder too.
  postPatch = ''
    substituteInPlace env.sh --replace-fail '[ -f "$root/run.conf" ] && source "$root/run.conf"
    state=$root/local' 'export state=''${XDG_DATA_HOME:-$HOME/.local/share}/victory-xmem
    [ -f "$state/run.conf" ] && source "$state/run.conf"'
    substituteInPlace run.sh \
      --replace-fail '$root/local' '$state' \
      --replace-fail '$root/run.conf"' '$state/run.conf"' \
      --replace-fail '--setenv=VICTORY_WARM_REST_CHILD=1' '--setenv=VICTORY_WARM_REST_CHILD=1 --setenv=GAME="$GAME"'
    substituteInPlace tools/bench-results.sh --replace-fail '$root/local' '$state'
  '';

  buildPhase = ''
    runHook preBuild
    cargo build --locked --release -p victory -j $NIX_BUILD_CORES
    runHook postBuild
  '';

  installPhase = with finalAttrs.passthru; ''
    runHook preInstall
    share=$out/share/victory-xmem
    mkdir -p $share/target/x86_64-pc-windows-msvc/release $share/deps/{system32,fsr4,xess} $out/bin
    cp -r env.sh run.sh run.conf.default tools presets config $share/
    install -m 755 ${./victory-xmem.sh} $share/victory-xmem.sh
    cp target/x86_64-pc-windows-msvc/release/victory.exe $share/target/x86_64-pc-windows-msvc/release/
    ln -s ${radv} $share/deps/mesa-inst
    # exit code 1: the warning that the zip's paths use backslashes
    unzip -j ${dlls.DXC} 'bin?x64?dxcompiler.dll' 'bin?x64?dxil.dll' -d $share/deps/dxc || [ $? = 1 ]
    ln -s ${dlls.FSR4} $share/deps/fsr4/amd_fidelityfx_upscaler_dx12.dll
    ln -s ${dlls.FSR4_FG} $share/deps/fsr4/amd_fidelityfx_framegeneration_dx12.dll
    ln -s ${dlls.XESS} $share/deps/xess/libxess.dll
    # what setup.sh prefix copies into the prefix's system32
    tar -xzf ${dlls.DXVK} -C $share/deps/system32 --strip-components 2 --wildcards '*/x64/dxgi.dll'
    ln -s ${dlls.D3DCOMPILER} $share/deps/system32/d3dcompiler_47.dll
    ln -s ${dlls.FSR4_DRIVER} $share/deps/system32/amdxcffx64.dll
    ln -s ${proton-ge-bin.steamcompattool}/files/lib/wine/x86_64-windows/amdxc64.dll $share/deps/system32/
    ln -s ${vkd3d}/bin/d3d12.dll ${vkd3d}/bin/d3d12core.dll $share/deps/system32/

    # run.sh too, for its restarts and the warm pass after play
    mv $share/run.sh $share/.run.sh-wrapped
    for wrapper in "$share/run.sh $share/.run.sh-wrapped" "$out/bin/victory-xmem $share/victory-xmem.sh"; do
      set -- $wrapper
      # with a 32-bit FreeType for Proton's 32-bit Wine, and SDL2, which
      # steam-run lack: Proton's winebus finds gamepads through SDL (run.sh
      # sets SDL_JOYSTICK_DISABLE_UDEV=1 for it); without it no pad is seen.
      # nixpkgs' SDL2 is sdl2-compat, which loads the SDL3 in its RUNPATH;
      # that one without Wayland, whose libxkbcommon Proton's older one
      # (LD_LIBRARY_PATH) shadows: SDL3 failed to load and winebus exited.
      makeWrapper ${
        lib.getExe
          (steam.override {
            extraLibraries = pkgs: [
              pkgs.freetype
              (pkgs.SDL2.override {
                sdl3 = pkgs.sdl3.override {
                  waylandSupport = false;
                  libdecorSupport = false;
                };
              })
            ];
          }).run-free
      } $1 --add-flags $2 \
        --set PROTON ${proton-ge-bin.steamcompattool} \
        --prefix PATH : ${
          lib.makeBinPath [
            coreutils
            gawk
            gnugrep
            gnused
            libnotify
            procps
            pulseaudio
            python3
            systemd
            util-linux
          ]
        }
    done
    runHook postInstall
  '';

  passthru = {
    # rust-toolchain.toml's Rust with the x86_64-pc-windows-msvc std, from
    # the official dist tarballs (nixpkgs' rustc has no msvc std)
    rust = stdenv.mkDerivation {
      pname = "rust-bin";
      version = "1.98.1";
      srcs = [
        (fetchurl {
          url = "https://static.rust-lang.org/dist/rust-1.98.1-x86_64-unknown-linux-gnu.tar.xz";
          hash = "sha256-UyazbFPeEdFIyPjatlU6PRAGws/TISNoMHP608MCYFs=";
        })
        (fetchurl {
          url = "https://static.rust-lang.org/dist/rust-std-1.98.1-x86_64-pc-windows-msvc.tar.xz";
          hash = "sha256-QnJ3ZKAaVNt0I+Q9sIqcgYQFZ5r2qaZ3Bo6M1Lg2EkI=";
        })
      ];
      sourceRoot = ".";
      nativeBuildInputs = [ autoPatchelfHook ];
      buildInputs = [
        zlib
        stdenv.cc.cc.lib
      ];
      installPhase = ''
        bash rust-*-x86_64-unknown-linux-gnu/install.sh --prefix=$out --disable-ldconfig \
          --components=rustc,cargo,rust-std-x86_64-unknown-linux-gnu
        bash rust-std-*-x86_64-pc-windows-msvc/install.sh --prefix=$out --disable-ldconfig
      '';
      dontStrip = true;
    };

    # MSVC CRT and Windows SDK in the /winsysroot layout build.sh links with
    msvc =
      (windows.overrideScope (
        _: _: {
          # fetchWinSdk, called in this scope, downloads only with the license accepted in its config
          config = config // {
            microsoftVisualStudioLicenseAccepted = true;
          };
        }
      )).sdk.overrideAttrs
        (old: {
          xwinArgs = old.xwinArgs ++ [ "--use-winsysroot-style" ];
        });

    # setup.sh's step_mesa: RADV only, with patches/mesa.patch
    radv = stdenv.mkDerivation (radv: {
      pname = "radv-victory-xmem";
      version = "26.3.1";
      src = fetchFromGitLab {
        domain = "gitlab.freedesktop.org";
        owner = "mesa";
        repo = "mesa";
        tag = "mesa-${radv.version}";
        hash = "sha256-wOftyyAhQT/gtCZrmVPnqkSPvUKJlSExTe0++5MZj44=";
      };
      patches = [ "${finalAttrs.passthru.pinnedPatches}/mesa.patch" ];
      strictDeps = true;
      depsBuildBuild = [ pkg-config ];
      nativeBuildInputs = [
        meson
        ninja
        pkg-config
        (python3.withPackages (ps: [
          ps.mako
          ps.pyyaml
          ps.packaging
        ]))
        glslang
        wayland-scanner
        flex
        bison
      ];
      buildInputs = [
        libdrm
        expat
        zlib
        zstd
        elfutils
        libdisplay-info
        wayland
        wayland-protocols
        libx11
        libxcb
        libxext
        libxfixes
        libxrandr
        libxrender
        libxshmfence
        libxxf86vm
        xorgproto
      ];
      # setup.sh leaves the features it does not name on auto
      mesonAutoFeatures = "auto";
      mesonBuildType = "release";
      mesonFlags = [
        "-Db_ndebug=true"
        "-Dvulkan-drivers=amd"
        "-Dgallium-drivers="
        "-Dplatforms=x11,wayland"
        "-Dllvm=disabled"
        "-Dgles1=disabled"
        "-Dgles2=disabled"
        "-Dopengl=false"
        "-Dgbm=disabled"
        "-Dglx=disabled"
        "-Degl=disabled"
        "-Dvideo-codecs="
        "-Dvulkan-layers="
        "-Dtools="
        "-Dvalgrind=disabled"
        "-Dradv-build-id=${lib.head radv.passthru.buildId}"
      ];
      # setup.sh's RADV_BUILD_ID: the id and the hash of the patch's compiler part
      passthru.buildId = [
        "f48b5c0d2a13e9765f0b42d8c9e5137a02f6b9d4"
        "01b6833579ba5891"
      ];
    });

    # setup.sh's step_vkd3d: patches/vkd3d.patch and its dxil-spirv part
    vkd3d = vkd3d-proton.dll.overrideAttrs (old: {
      src = fetchFromGitHub {
        owner = "HansKristian-Work";
        repo = "vkd3d-proton";
        rev = "71cae091b06571e51446cf2a937f0b04c237c04d";
        fetchSubmodules = true;
        hash = "sha256-4EHYkhyZwrAJ52btQB//UtRTl5oNnnCpD+sNpAMMz44=";
      };
      patches = [ "${finalAttrs.passthru.pinnedPatches}/vkd3d.patch" ];
      # what nixpkgs' postPatch reads from its src instead of git describe
      prePatch = ''
        mkdir .nixpkgs-auxfiles
        echo ${lib.substring 0 15 finalAttrs.passthru.vkd3d.src.rev} > .nixpkgs-auxfiles/vkd3d_build
        echo ${finalAttrs.passthru.vkd3d.src.rev} > .nixpkgs-auxfiles/vkd3d_version
      '';
      postPatch = old.postPatch + ''
        patch -p1 -d subprojects/dxil-spirv < ${finalAttrs.passthru.pinnedPatches}/vkd3d.dxil-spirv.patch
      '';
    });

    # setup.sh's downloads, by its variable names
    dlls = {
      DXC = fetchurl {
        url = "https://github.com/microsoft/DirectXShaderCompiler/releases/download/v1.9.2609/dxc_2026_09_29.zip";
        hash = "sha256-rTGx/IRDF10gT3emEf2z7y7EJ1m9wvEWc2jeJKSn5/E=";
      };
      DXVK = fetchurl {
        url = "https://github.com/doitsujin/dxvk/releases/download/v3.1.1/dxvk-3.1.1.tar.gz";
        hash = "sha256-QFZbSnJKrcRDP6TgELSyORbZsfG67uZOFxhtuU9U5gg=";
      };
      D3DCOMPILER = fetchurl {
        url = "https://raw.githubusercontent.com/mozilla/fxc2/9aba9b11079303d5577e0e3eb455f4d00f3b5946/dll/d3dcompiler_47.dll";
        hash = "sha256-RDK70aOQh08/ClA9RcxI00arw6jAITwon0thW/DuhPM=";
      };
      FSR4 = fetchurl {
        url = "https://raw.githubusercontent.com/GPUOpen-LibrariesAndSDKs/FidelityFX-SDK/v2.4.0/Kits/FidelityFX/signedbin/amd_fidelityfx_upscaler_dx12.dll";
        hash = "sha256-qtT8zMspCEplX5pPn2E70iyMA/tKD4hAFIzGVDtMys4=";
      };
      FSR4_FG = fetchurl {
        url = "https://raw.githubusercontent.com/GPUOpen-LibrariesAndSDKs/FidelityFX-SDK/v2.4.0/Kits/FidelityFX/signedbin/amd_fidelityfx_framegeneration_dx12.dll";
        hash = "sha256-5oQyUvWLA0Gg2A9qILwNhAZD7pW8SMIsrAh0U0RXe7Y=";
      };
      # setup.sh's hash is of the decompressed DLL
      FSR4_DRIVER = fetchurl {
        url = "https://loathingKernel.github.io/proton-upscalers/amdxcffx64_v4.1.1_398EA93C15D554EFB7ECE1F4CD057554.xz";
        hash = "sha256-Tn3DeuvqOpDj08xD4kyytUF2slNTFfINvmOzt8/Fax4=";
        downloadToTemp = true;
        nativeBuildInputs = [ xz ];
        postFetch = ''xz -d < "$downloadedFile" > "$out"'';
      };
      XESS = fetchurl {
        url = "https://raw.githubusercontent.com/intel/xess/v3.0.2/bin/libxess.dll";
        hash = "sha256-JRZZ3YSj6E3mfIhqQYbgHz7KSbAGQZBv44u2uAfl1bc=";
      };
    };

    # The src's patches, once its setup.sh and rust-toolchain.toml pin what
    # this file builds: every build here waits for this check.
    pinnedPatches = runCommand "victory-xmem-patches" { } ''
      cd ${finalAttrs.src}
      for pin in ${
        with finalAttrs.passthru;
        lib.escapeShellArgs (
          [
            "MESA=(https://gitlab.freedesktop.org/mesa/mesa.git mesa-${radv.version})"
            "RADV_BUILD_ID=(${toString radv.passthru.buildId})"
            "VKD3D=(https://github.com/HansKristian-Work/vkd3d-proton ${vkd3d.src.rev})"
            ''channel = "${rust.version}"''
          ]
          ++ lib.mapAttrsToList (
            name: dll:
            "${name}=(${lib.head dll.urls} ${
              builtins.convertHash {
                hash = dll.outputHash;
                toHashFormat = "base16";
              }
            })"
          ) dlls
        )
      }; do
        if ! grep -qxF -- "$pin" setup.sh rust-toolchain.toml; then
          echo "victory-xmem: setup.sh or rust-toolchain.toml no longer has '$pin': update pkgs/victory-xmem/package.nix to its pins" >&2
          exit 1
        fi
      done
      cp -r patches $out
    '';

    updateScript = nix-update-script {
      extraArgs = [
        "--flake"
        "--version=branch"
        "--system"
        "x86_64-linux"
      ];
    };
  };

  meta = {
    description = "Runs an Xbox Series game dump on Linux with AMD RDNA 2/3/4 GPUs";
    homepage = "https://github.com/lobomfz/VIctory-xmem";
    # unfree: the fetched DLLs (FSR 4, XeSS, d3dcompiler_47, amdxcffx64)
    license = with lib.licenses; [
      gpl3Plus
      unfree
    ];
    platforms = [ "x86_64-linux" ];
    mainProgram = "victory-xmem";
  };
})
