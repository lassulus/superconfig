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
    rev = "820df31b3058b2803a292a2ddc3651794d1e0158";
    hash = "sha256-Dl9LEnONSB7zJcCvbL+fxLvnJxKsimMBINEsTofAUCc=";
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
# Releases a seen UDP address whose probes go unanswered, so a flushed NAT
# mapping no longer keeps both ends on a relayed path (Mic92/tincr#184).
lib.throwIf (srcHas "crates/tincd/src/udp_path.rs" "fn release_unanswered_seen(")
  "pkgs/tincr: the pinned tincr has release_unanswered_seen, remove release-unanswered-seen.patch"
  # Announces a direct peer's NAT-mapped UDP port in our edge, so a pair
  # relayed elsewhere finds it again after the NAT rebinds (radio <-> styx).
  lib.throwIf
  (srcHas "crates/tincd/src/daemon/gossip/send.rs" "fn advertise_udp_edge_addr(")
  "pkgs/tincr: the pinned tincr has advertise_udp_edge_addr, remove advertise-nat-udp-port.patch"
  # Re-announces that port when a confirmed path follows a NAT rebind, so
  # third nodes stop probing the old one (coaxmetal <-> styx).
  lib.throwIf
  (srcHas "crates/tincd/src/daemon/net/rx.rs" "moved from {old} to {src}")
  "pkgs/tincr: the pinned tincr re-advertises roamed UDP paths, remove readvertise-roamed-udp.patch"
  # Keeps a relayed MTU hint from pushing mtu below the minmtu our own
  # probes proved (starkstrom saw `pmtu 989 (min 1003)` for shodan).
  lib.throwIf
  (srcHas "crates/tincd/src/pmtu.rs" "fn lift_mtu_to_minmtu(")
  "pkgs/tincr: the pinned tincr floors provisional MTUs, remove provisional-mtu-floor.patch"
  # OnDemand mode + wake doorbell from Lassulus/tincr android-ondemand; the
  # relay side lets sleeping phones park a doorbell here (massulus).
  lib.throwIf
  (srcHas "crates/tincd/src/daemon.rs" "mod dormant;")
  "pkgs/tincr: the pinned tincr has the OnDemand doorbell, remove ondemand.patch"
  # Probes an unanswered peer from a fresh UDP port, so NAT mappings of the
  # listen port held by another host (a stale phone mapping on atlas's
  # router, the yellow container on neoprism) no longer keep a pair on TCP.
  lib.throwIf
  (srcHas "crates/tincd/src/listen.rs" "fn open_fresh_udp(")
  "pkgs/tincr: the pinned tincr probes from a fresh UDP port, remove fresh-udp-port.patch"
  # Rekeys tunnels in-band on KeyExpire, so the old session keeps carrying
  # data while the handshake travels a stalled relay (radio <-> starkstrom
  # died at every hourly rekey).
  lib.throwIf
  (srcHas "crates/tincd/src/daemon/periodic.rs" "Periodic SPTPS rekey of every validkey tunnel, in-band")
  "pkgs/tincr: the pinned tincr rekeys in-band, remove rekey-keep-old-tx.patch"
  rustPlatform.buildRustPackage
  {
    pname = "tincr";
    version = "0-unstable-2026-12-07";

    inherit src;

    patches = [
      ./release-unanswered-seen.patch
      ./advertise-nat-udp-port.patch
      ./readvertise-roamed-udp.patch
      ./provisional-mtu-floor.patch
      ./ondemand.patch
      ./fresh-udp-port.patch
      ./rekey-keep-old-tx.patch
    ];

    cargoHash = "sha256-328xquESqf/HKOgXqa6Yhd02+BWEzaMFJZbwVYEs/pc=";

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

    postInstall = ''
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
