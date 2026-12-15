# shellcheck shell=bash
# Build the watch face (face/) for lass's Descent Mk3i sizes, with the
# context endpoint and the watch token baked in as property defaults:
# sideloaded apps get no settings through Gadgetbridge.
#
# The Connect IQ SDK (unfree) and the device files (Garmin login) are used
# from outside the Nix store only, so nothing of them reaches a derivation,
# CI or cache.lassul.us.
usage() {
  cat <<USAGE
usage: garmin-face-build --token-file FILE --key KEY.der [options]

  --token-file FILE   watch token (secrets.store.watch-context on coaxmetal)
  --key FILE          Connect IQ developer key (DER, PKCS#8), see below
  --url URL           context service (default: https://watch.lassul.us)
  --devices DIR       Connect IQ device files, the directory with
                      descentmk343mm/ and descentmk351mm/
                      (default: ~/.Garmin/ConnectIQ/Devices)
  --sdk DIR           unpacked Connect IQ SDK (default: download $SDK_VERSION
                      to \${XDG_CACHE_HOME:-~/.cache}/garmin-face)
  --out DIR           where the .prg files go (default: .)

A developer key, outside the repository:
  openssl genrsa -out key.pem 4096
  openssl pkcs8 -topk8 -inform PEM -outform DER -in key.pem -out key.der -nocrypt
USAGE
}

url=https://watch.lassul.us
device_dir=$HOME/.Garmin/ConnectIQ/Devices
sdk=
out=.
token_file=
key=
while [ $# -gt 0 ]; do
  case $1 in
    --token-file) token_file=$2; shift 2 ;;
    --key) key=$2; shift 2 ;;
    --url) url=$2; shift 2 ;;
    --devices) device_dir=$2; shift 2 ;;
    --sdk) sdk=$2; shift 2 ;;
    --out) out=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 1 ;;
  esac
done
if [ -z "$token_file" ] || [ -z "$key" ]; then
  usage >&2
  exit 1
fi

if [ -z "$sdk" ]; then
  sdk=${XDG_CACHE_HOME:-$HOME/.cache}/garmin-face/connectiq-sdk-$SDK_VERSION
  if [ ! -e "$sdk/bin/monkeybrains.jar" ]; then
    mkdir -p "$sdk.tmp"
    curl -fL -o "$sdk.tmp/sdk.zip" "$SDK_URL"
    echo "$SDK_SHA256  $sdk.tmp/sdk.zip" | sha256sum -c
    unzip -q "$sdk.tmp/sdk.zip" -d "$sdk.tmp/sdk"
    mv "$sdk.tmp/sdk" "$sdk"
    rm -rf "$sdk.tmp"
  fi
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# The compiler looks for the device files in ~/.Garmin/ConnectIQ/Devices.
mkdir -p "$work/home/.Garmin/ConnectIQ"
ln -s "$(realpath "$device_dir")" "$work/home/.Garmin/ConnectIQ/Devices"
mkdir -p "$out"

xml() {
  sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

monkeyc() {
  java -Xms1g -Djava.awt.headless=true -Dfile.encoding=UTF-8 -Duser.home="$work/home" \
    -cp "$sdk/bin/monkeybrains.jar" com.garmin.monkeybrains.Monkeybrains "$@"
}

cp -r "$FACE_SRC" "$work/face"
chmod -R u+w "$work/face"
cat > "$work/face/resources/properties.xml" <<PROPERTIES
<resources>
  <properties>
    <property id="context_url" type="string">$(printf %s "$url/context" | xml)</property>
    <property id="token" type="string">$(tr -d '\n' < "$token_file" | xml)</property>
  </properties>
</resources>
PROPERTIES

for device in $DEVICES; do
  monkeyc -d "$device" -f "$work/face/monkey.jungle" -y "$key" -r -w -l 3 \
    -o "$work/bin/garmin-face-$device.prg"
  cp "$work/bin/garmin-face-$device.prg" "$out/"
done
