#!/usr/bin/env bash
# Prints on the Phomemo M220 label printer, which the phone passes on from
# port 9100 (machines/massulus/droid-nix.nix).

usage() {
  cat <<EOF
Usage: label [OPTIONS] TEXT
       label [OPTIONS] --image FILE

OPTIONS:
    -q, --qr DATA      QR code left of the text
    -i, --image FILE   print an image instead of text
    -s, --size WxH     label size in mm (default: 40x30)
    -n, --copies N     number of labels (default: 1)
    -p, --preview PNG  write the label to PNG instead of printing it
    -H, --host HOST    default: massulus.r
EOF
}

size=40x30 copies=1 host=massulus.r qr="" image="" preview=""
args=$(getopt -n label -o q:i:s:n:p:H:h -l qr:,image:,size:,copies:,preview:,host:,help -- "$@") || exit 2
eval set -- "$args"
while [ "$1" != -- ]; do
  case $1 in
  -q | --qr) qr=$2 ;;
  -i | --image) image=$2 ;;
  -s | --size) size=$2 ;;
  -n | --copies) copies=$2 ;;
  -p | --preview) preview=$2 ;;
  -H | --host) host=$2 ;;
  -h | --help)
    usage
    exit
    ;;
  esac
  shift 2
done
shift
text="$*"
if [[ -z $text$qr$image || ! $size =~ ^[0-9]+x[0-9]+$ || ! $copies =~ ^[1-9][0-9]*$ ]]; then
  usage >&2
  exit 2
fi

# 8 dots per mm; 1 mm stays free on every side.
width=$((${size%x*} * 8)) height=$((${size#*x} * 8))
w=$((width - 16)) h=$((height - 16))
if ((width > 576 || w < 1 || h < 1)); then
  echo "label: the printer prints labels up to 72 mm wide" >&2
  exit 2
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

parts=()
if [ -n "$image" ]; then
  magick "$image" -auto-orient +repage -background white -flatten -resize "${w}x$h" "$tmp/image.png"
  parts+=("$tmp/image.png")
else
  if [ -n "$qr" ]; then
    side=$((w < h ? w : h))
    if [ -n "$text" ] && ((side > w / 2)); then side=$((w / 2)); fi
    printf %s "$qr" | qrencode -m 0 -s 1 -o "$tmp/qr.png"
    # Whole dots per module, or it does not scan.
    modules=$(magick identify -format %w "$tmp/qr.png")
    scale=$((side / modules))
    if ((scale < 2)); then
      echo "label: too much data for a QR code on this label" >&2
      exit 1
    fi
    magick "$tmp/qr.png" -scale "${scale}00%" "$tmp/qr.png"
    parts+=("$tmp/qr.png")
    w=$((w - side - 16))
  fi
  if [ -n "$text" ]; then
    printf %s "$text" >"$tmp/text"
    # Without a point size, caption: takes the largest that fits.
    magick -background white -fill black -font "$LABEL_FONT" -gravity center \
      -size "${w}x$h" "caption:@$tmp/text" "$tmp/text.png"
    if [ -n "$qr" ]; then parts+=(-size 16x1 xc:white); fi
    parts+=("$tmp/text.png")
  fi
fi
magick "${parts[@]}" -background white -gravity center +append \
  -extent "${width}x$height" +repage -colorspace gray "$tmp/label.png"
if [ -n "$image" ]; then
  magick "$tmp/label.png" -dither FloydSteinberg -monochrome "$tmp/label.png"
else
  magick "$tmp/label.png" -threshold 50% "$tmp/label.png"
fi
if [ -n "$preview" ]; then
  magick "$tmp/label.png" "$preview"
  exit
fi

# The labels are at the right end of the 576 dots (72 bytes) wide head.
magick "$tmp/label.png" -background white -gravity east -extent "576x$height" \
  -negate -depth 1 "gray:$tmp/bits"
{
  for ((i = 0; i < copies; i++)); do
    # speed 5, density 10, labels with gaps
    printf '\x1b\x4e\x0d\x05\x1b\x4e\x04\x0a\x1f\x11\x0a'
    # raster: bytes per line, lines (little endian), 1 = black
    # shellcheck disable=SC2059
    printf "$(printf '\\x1d\\x76\\x30\\x00\\x48\\x00\\x%02x\\x%02x' $((height % 256)) $((height / 256)))"
    cat "$tmp/bits"
    # end of the label, feed to the next gap
    printf '\x1f\xf0\x05\x00\x1f\xf0\x03\x00'
  done
} >"$tmp/job"
# The answer is the printer's status bytes, or why the phone cannot reach it.
socat -t 15 - "TCP:$host:9100,connect-timeout=20" <"$tmp/job" >"$tmp/answer"
if grep -a droid-nix-bluetooth-serial: "$tmp/answer" >&2; then exit 1; fi
