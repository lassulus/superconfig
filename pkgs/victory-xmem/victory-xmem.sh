#!/usr/bin/env bash
# victory-xmem [play|shaders|warm] [VAR=value...] in the game dump folder:
# sets up the Wine prefix as `setup.sh prefix` does, then runs run.sh.
# shellcheck disable=SC1091,SC2154 # $state comes from upstream's env.sh
set -euo pipefail
root=$(dirname "$0")
if [ ! -f game_scarlett_master.exe ]; then
  echo "victory-xmem: no game_scarlett_master.exe in $PWD: run it in the game dump folder" >&2
  exit 1
fi
mode=play
case "${1:-}" in
shaders | warm | play)
  mode=$1
  shift
  ;;
esac
source "$root/env.sh"
mkdir -p "$state"
# run.conf.default commented out, as run.sh's first run writes it
[ -f "$state/run.conf" ] || sed -E 's/^([A-Za-z0-9_]+=)/#\1/' "$root/run.conf.default" >"$state/run.conf"
if [ ! -f "$WINEPREFIX/system.reg" ]; then
  WINEDLLOVERRIDES='mscoree,mshtml=d;winemenubuilder.exe=d' WINESERVER="$WINESERVER_BIN" "$WINE_BIN" wineboot -u
  "$WINESERVER_BIN" -w
fi
sys=$WINEPREFIX/drive_c/windows/system32
for dll in "$root"/deps/system32/*.dll; do
  cmp -s "$dll" "$sys/${dll##*/}" || install -m 644 "$dll" "$sys/"
done
# GAME also in the environment, for run.sh's check before it reads its arguments
GAME=$PWD exec "$root/.run.sh-wrapped" "$mode" GAME="$PWD" "$@"
