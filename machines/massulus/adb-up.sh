# shellcheck shell=bash
# adb-up: adb on this phone from droid-nix. Switches adbd to TCP port 5555,
# which stays until the next reboot, also without Wi-Fi. Needs Wireless
# debugging (Developer options) once per boot, and a one-time pairing:
# `adb pair localhost:<port> <code>` from "Pair device with pairing code",
# run while that dialog stays on screen (split screen).

# Connect to $1 and succeed only if it is usable. A stale entry from an
# earlier connect (Wireless debugging switched off and on again) stays in
# the server as "offline" and `adb connect` then says "already connected",
# so drop it first and check the state, not adb connect's message.
up() {
  adb disconnect "$1" >/dev/null 2>&1 || true
  adb connect "$1" >/dev/null 2>&1 || true
  for _ in 1 2 3; do
    [ "$(adb -s "$1" get-state 2>/dev/null)" = device ] && return 0
    sleep 1
  done
  adb disconnect "$1" >/dev/null 2>&1 || true
  return 1
}

if up localhost:5555; then
  echo "adb is up: localhost:5555"
  exit 0
fi
# Wireless debugging listens on a random port; adb's mdns lookup is not
# built into nixpkgs' adb, so try the open ports in its range.
target=""
for p in $(nmap -sT -Pn -n -p 30000-49999 --open -oG - localhost 2>/dev/null | grep -o '[0-9]*/open' | cut -d/ -f1); do
  if up "localhost:$p"; then
    target=localhost:$p
    break
  fi
done
if [ -z "$target" ]; then
  echo "Wireless debugging not reachable: switch it on in Developer options." >&2
  echo "Not paired yet? Pair device with pairing code, then: adb pair localhost:<port> <code>" >&2
  exit 1
fi
adb -s "$target" tcpip 5555 >/dev/null
adb disconnect "$target" >/dev/null 2>&1 || true
for _ in $(seq 10); do
  sleep 1
  if up localhost:5555; then
    echo "adb is up: localhost:5555 until the next reboot; Wireless debugging and Wi-Fi can go off"
    exit 0
  fi
done
echo "adbd did not come up on port 5555" >&2
exit 1
