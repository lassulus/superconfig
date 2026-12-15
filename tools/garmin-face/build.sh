# shellcheck shell=bash
# Build the watch face (face/), the lights app (lights/) and our
# GarminHomeAssistant (pinned upstream, HA_SRC) for lass's Descent Mk3i sizes,
# with endpoints and tokens baked in as property defaults: sideloaded apps get
# no settings through Gadgetbridge.
#
# The Connect IQ SDK (unfree) and the device files (Garmin login) are used
# from outside the Nix store only, so nothing of them reaches a derivation,
# CI or cache.lassul.us.
usage() {
  cat <<USAGE
usage: garmin-face-build --token-file FILE --ha-token-file FILE --key KEY.der [options]

  --token-file FILE     watch token (secrets.store.watch-context on coaxmetal)
  --ha-token-file FILE  Home Assistant long-lived access token for
                        GarminHomeAssistant
  --key FILE            Connect IQ developer key (DER, PKCS#8), see below
  --url URL             context service (default: https://watch.lassul.us)
  --ha-url URL          Home Assistant API (default: https://hass.lassul.us/api)
  --devices DIR         Connect IQ device files, the directory with
                        descentmk343mm/ and descentmk351mm/
                        (default: ~/.Garmin/ConnectIQ/Devices)
  --sdk DIR             unpacked Connect IQ SDK (default: download $SDK_VERSION
                        to \${XDG_CACHE_HOME:-~/.cache}/garmin-face)
  --out DIR             where the .prg files go (default: .)

A developer key, outside the repository:
  openssl genrsa -out key.pem 4096
  openssl pkcs8 -topk8 -inform PEM -outform DER -in key.pem -out key.der -nocrypt
USAGE
}

url=https://watch.lassul.us
ha_url=https://hass.lassul.us/api
device_dir=$HOME/.Garmin/ConnectIQ/Devices
sdk=
out=.
token_file=
ha_token_file=
key=
while [ $# -gt 0 ]; do
  case $1 in
    --token-file) token_file=$2; shift 2 ;;
    --ha-token-file) ha_token_file=$2; shift 2 ;;
    --key) key=$2; shift 2 ;;
    --url) url=$2; shift 2 ;;
    --ha-url) ha_url=$2; shift 2 ;;
    --devices) device_dir=$2; shift 2 ;;
    --sdk) sdk=$2; shift 2 ;;
    --out) out=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 1 ;;
  esac
done
if [ -z "$token_file" ] || [ -z "$ha_token_file" ] || [ -z "$key" ]; then
  usage >&2
  exit 1
fi
token=$(tr -d '\n' < "$token_file")
ha_token=$(tr -d '\n' < "$ha_token_file")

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
  printf %s "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

# replace FROM TO FILE: like substituteInPlace --replace-fail, so a changed
# upstream fails the build instead of silently keeping its value
replace() {
  grep -qF -- "$1" "$3" || { echo "not found in $3: $1" >&2; exit 1; }
  FROM=$1 TO=$2 perl -0pi -e 's/\Q$ENV{FROM}\E/$ENV{TO}/g' "$3"
}

monkeyc() {
  java -Xms1g -Djava.awt.headless=true -Dfile.encoding=UTF-8 -Duser.home="$work/home" \
    -cp "$sdk/bin/monkeybrains.jar" com.garmin.monkeybrains.Monkeybrains "$@"
}

cp -r "$FACE_SRC" "$work/face"
cp -r "$LIGHTS_SRC" "$work/lights"
cp -r "$HA_SRC" "$work/ha"
chmod -R u+w "$work/face" "$work/lights" "$work/ha"
cat > "$work/face/resources/properties.xml" <<PROPERTIES
<resources>
  <properties>
    <property id="context_url" type="string">$(xml "$url/context")</property>
    <property id="token" type="string">$(xml "$token")</property>
  </properties>
</resources>
PROPERTIES
cat > "$work/lights/resources/properties.xml" <<PROPERTIES
<resources>
  <properties>
    <property id="url" type="string">$(xml "$url")</property>
    <property id="token" type="string">$(xml "$token")</property>
  </properties>
</resources>
PROPERTIES

# GarminHomeAssistant: our own app id (it can sit next to the store app; the
# complication the face opens it by comes from resources-complication, not
# from the id), only our devices, and the defaults of its settings. The menu
# (config_url) is served by watch-context, which wants the watch token in
# X-Watch-Token; GarminHomeAssistant sends its custom header with every
# request, to Home Assistant too.
cp "$work/ha/source/ClientId.mc.unpopulated" "$work/ha/source/ClientId.mc"
cp "$HA_JUNGLE" "$work/ha/lass.jungle"
replace 'id="98c36259-498a-4458-9cef-74a273ad2bc3"' "id=\"$HA_APP_ID\"" "$work/ha/manifest.xml"
sed -i '/<iq:product id=/{/id="descentmk3\(43\|51\)mm"/!d}' "$work/ha/manifest.xml"
properties=$work/ha/resources/settings/properties.xml
for setting in \
  "api_url=$ha_url" \
  "api_key=$ha_token" \
  "config_url=$url/menu" \
  "user_http_header1_name=X-Watch-Token" \
  "user_http_header1_value=$token"; do
  id=${setting%%=*}
  replace "<property id=\"$id\" type=\"string\"></property>" \
    "<property id=\"$id\" type=\"string\">$(xml "${setting#*=}")</property>" "$properties"
done

for device in $DEVICES; do
  monkeyc -d "$device" -f "$work/face/monkey.jungle" -y "$key" -r -w -l 3 \
    -o "$work/bin/garmin-face-$device.prg"
  monkeyc -d "$device" -f "$work/lights/monkey.jungle" -y "$key" -r -w -l 3 \
    -o "$work/bin/lights-$device.prg"
  monkeyc -d "$device" -f "$work/ha/lass.jungle" -y "$key" -r -w \
    -o "$work/bin/home-assistant-$device.prg"
  cp "$work/bin/garmin-face-$device.prg" "$work/bin/lights-$device.prg" \
    "$work/bin/home-assistant-$device.prg" "$out/"
done
