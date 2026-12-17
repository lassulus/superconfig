# shellcheck shell=bash
# Saves the current output layout as the kanshi profile for exactly this set
# of screens, replacing the one saved before for the same set, and reloads
# kanshi. Screens are matched by make/model/serial (connector names like
# DP-11 change between plugs), the internal panel (no serial) by connector.
config=${XDG_CONFIG_HOME:-$HOME/.config}/kanshi/config
mkdir -p "$(dirname "$config")"
touch "$config"

outputs=$(swaymsg -t get_outputs -r | jq -r '
  map(select(.name | startswith("HEADLESS") | not))
  | sort_by(.name)
  | .[]
  | (if .serial == "Unknown" or .serial == "" then .name
     else "\(.make) \(.model) \(.serial)" end) as $id
  | if .active then
      "  output \"\($id)\" enable mode \(.current_mode.width)x\(.current_mode.height)@\(.current_mode.refresh / 1000)Hz position \(.rect.x),\(.rect.y) scale \(.scale) transform \(.transform)"
    else
      "  output \"\($id)\" disable"
    end')

# The profile name identifies the set of screens, so saving again replaces it.
name=saved-$(printf '%s\n' "$outputs" | sed -E 's/^  output "([^"]*)".*/\1/' | sort | sha256sum | cut -c1-8)
summary=$(printf '%s\n' "$outputs" | sed -E 's/^  output "([^"]*)" (enable .*position ([^ ]*).*|disable)/\1 \3/')

tmp=$(mktemp)
awk -v start="profile $name {" '
  $0 == start { skip = 1; next }
  skip && $0 == "}" { skip = 0; next }
  !skip' "$config" >"$tmp"
# sway's headless outputs (tablet-screen) come and go under changing names and
# count as connected heads for kanshi: match any number of them, untouched.
printf 'profile %s {\n%s\n  ...output "Unknown Unknown Unknown"\n}\n' "$name" "$outputs" >>"$tmp"
mv "$tmp" "$config"

systemctl --user restart kanshi.service
notify-send "Screen layout saved" "$summary"
