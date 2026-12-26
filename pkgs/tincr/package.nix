{
  lib,
  rustPlatform,
  fetchFromGitHub,
  installShellFiles,
  pkg-config,
  openssl,
}:
let
  src = fetchFromGitHub {
    owner = "Mic92";
    repo = "tincr";
    rev = "a1325728c8b8aa26f9dec66e303f87c62e3a99c8";
    hash = "sha256-/vFbPEGStRahXip3Xl6jCsqqBmALVsZCgelj0xbjWkk=";
  };

  # Reads the pinned source at eval time (a locked fetch, no IFD). Skipped
  # while update.sh has the hash blanked to probe for the new one.
  srcHas =
    file: needle:
    src.outputHash != lib.fakeHash
    && lib.hasInfix needle (
      builtins.readFile "${
        builtins.fetchTree {
          type = "github";
          inherit (src) owner repo rev;
          narHash = src.outputHash;
        }
      }/${file}"
    );
in
rustPlatform.buildRustPackage {
  pname = "tincr";
  version = "0-unstable-2026-12-25";

  inherit src;

  patches =
    # Keeps the measured MTU of an idle UDP path, so once-a-minute traffic does
    # not send its large packets through a relay (radio <-> shodan).
    lib.throwIf (srcHas "crates/tincd/src/daemon/tx_control.rs" "measured = tunnel.path.minmtu();")
      "pkgs/tincr: the pinned tincr keeps the MTU of idle paths, remove idle-pmtu.patch"
      [ ./idle-pmtu.patch ]
    # Advertises the NAT-mapped UDP port of a peer whose UDP was confirmed
    # before it connected, so others can reach it (coaxmetal <-> shodan).
    ++
      lib.throwIf (srcHas "crates/tincd/src/daemon/connect.rs" "advertise_udp_edge_addr(")
        "pkgs/tincr: the pinned tincr advertises the UDP port on connect, remove advertise-udp-on-activate.patch"
        [ ./advertise-udp-on-activate.patch ];

  cargoHash = "sha256-kKwPWRdAlHESAZaQXJnAB5iIZKlHsSaL9HdWQ7iaX/o=";

  # Just the deployable bin crates; --workspace would pull tinc-ffi's cc.
  cargoBuildFlags = [
    "-p"
    "tincd"
    "-p"
    "tinc-tools"
  ];

  # netns tests need bwrap+userns the build sandbox lacks.
  doCheck = false;

  # The repo's .cargo/config.toml builds x86_64-linux for x86-64-v3 (AVX2),
  # which dies with SIGILL on pre-Haswell CPUs (icarus, shodan: Ivy Bridge).
  # An env RUSTFLAGS replaces those target rustflags (cargo doesn't merge
  # them): keep the frame pointers, drop the CPU floor. Same as upstream's
  # nix/tincd.nix baselineCpu; the AEAD is OpenSSL with runtime dispatch.
  env.RUSTFLAGS = "-C force-frame-pointers=yes";

  # tinc-crypto's ChaPoly backend links openssl-sys against system openssl.
  nativeBuildInputs = [
    installShellFiles
    pkg-config
  ];
  buildInputs = [ openssl ];

  # The tinc CLI is part of the tincd binary, picked by its name.
  postInstall = ''
    ln -s tincd $out/bin/tinc
    installManPage man/*.[0-9]
  '';

  passthru.updateScript = ./update.sh;

  meta = {
    description = "Drop-in Rust rewrite of tinc 1.1 VPN (SPTPS-only, Ed25519)";
    homepage = "https://github.com/Mic92/tincr";
    license = lib.licenses.gpl2Plus;
    mainProgram = "tincd";
    platforms = lib.platforms.linux ++ lib.platforms.darwin;
  };
}
