# shellcheck shell=bash
# adb-up: adb on this phone from droid-nix. Switches adbd to TCP port 5555,
# which stays until the next reboot, also without Wi-Fi. Needs Wireless
# debugging (Developer options; only on Wi-Fi) once per boot, and a one-time
# pairing: `adb pair localhost:<port> <code>` from "Pair device with pairing
# code", run while that dialog stays on screen (split screen).
if adb connect localhost:5555 2>&1 | grep -q 'connected to'; then
  echo "adb is up: localhost:5555"
  exit 0
fi
adb disconnect localhost:5555 >/dev/null 2>&1 || true
# Wireless debugging listens on a random port; adb's mdns lookup is not
# built into nixpkgs' adb, so try the open ports in its range.
target=""
for p in $(nmap -sT -Pn -n -p 30000-49999 --open -oG - localhost 2>/dev/null | grep -o '[0-9]*/open' | cut -d/ -f1); do
  if adb connect "localhost:$p" 2>&1 | grep -q 'connected to'; then target=localhost:$p; break; fi
done
if [ -z "$target" ]; then
  echo "Wireless debugging not reachable: connect to Wi-Fi, switch it on in Developer options (and pair once)" >&2
  exit 1
fi
adb -s "$target" tcpip 5555 >/dev/null
adb disconnect "$target" >/dev/null 2>&1 || true
for _ in $(seq 10); do
  sleep 1
  if adb connect localhost:5555 2>&1 | grep -q 'connected to'; then
    echo "adb is up: localhost:5555 until the next reboot; Wireless debugging and Wi-Fi can go off"
    exit 0
  fi
done
echo "adbd did not come up on port 5555" >&2
exit 1
