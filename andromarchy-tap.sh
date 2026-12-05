#!/bin/bash
# Andromarchy tap: sends Android a real finger tap where the mouse pointer is.
#
# Waydroid hands Android the mouse as a mouse. fake_touch only relabels the event's
# source, so web pages inside apps (EA's age prompt, sign-in pages) still see a mouse
# click and ignore it. A tap injected with `input touchscreen` has a finger tool type
# and works everywhere. It goes through adb as the shell user, so no password is needed.
#
# Usage: andromarchy-tap.sh            tap under the pointer
#        andromarchy-tap.sh --dry-run  print where it would tap, send nothing
set -uo pipefail

ADB_PORT=5555
dry=false
[ "${1:-}" = "--dry-run" ] && dry=true

fail() {
  echo "$1" >&2
  $dry || notify-send -a Andromarchy -u low "Andromarchy" "$1" 2>/dev/null
  exit 1
}

command -v adb >/dev/null || fail "adb is missing: install android-tools"
command -v hyprctl >/dev/null || fail "Hyprland is not running"

read -r cx cy < <(hyprctl cursorpos -j | jq -r '"\(.x|floor) \(.y|floor)"')

# The Waydroid window under the pointer, on a workspace that is shown right now.
# Several can overlap: the most recently focused one is on top.
win=$(jq -n -c --argjson x "$cx" --argjson y "$cy" \
  --argjson clients "$(hyprctl clients -j)" --argjson monitors "$(hyprctl monitors -j)" '
  ([$monitors[] | .activeWorkspace.id, (.specialWorkspace.id // empty)]) as $shown
  | [$clients[]
     | select(.mapped and (.hidden | not))
     | select(.class | test("^(waydroid\\.|Waydroid$)"))
     | select(.workspace.id as $w | $shown | index($w))
     | select($x >= .at[0] and $x < .at[0] + .size[0] and $y >= .at[1] and $y < .at[1] + .size[1])]
  | sort_by(.focusHistoryID) | first // empty')
[ -n "$win" ] || fail "The pointer is not over a Waydroid window"

ip=$(waydroid status 2>/dev/null | sed -n 's/^IP address:[[:space:]]*//p')
[ -n "$ip" ] || fail "Android is not running"
target="$ip:$ADB_PORT"
if ! adb devices 2>/dev/null | grep -q "^$target[[:space:]]*device$"; then
  adb connect "$target" >/dev/null 2>&1
  adb devices 2>/dev/null | grep -q "^$target[[:space:]]*device$" || fail "Android is not answering on adb"
fi

# Android's display size: an override (waydroid width/height) wins over the physical size.
size=$(adb -s "$target" shell wm size 2>/dev/null | tr -d '\r' | awk -F': ' '/Override size/ {o=$2} /Physical size/ {p=$2} END {print (o != "" ? o : p)}')
aw=${size%x*}; ah=${size#*x}
[[ "$aw" =~ ^[0-9]+$ && "$ah" =~ ^[0-9]+$ ]] || fail "Could not read Android's screen size"

# The window shows the whole Android display, maybe scaled: map the pointer into it.
read -r ax ay < <(jq -r --argjson x "$cx" --argjson y "$cy" --argjson aw "$aw" --argjson ah "$ah" '
  [(($x - .at[0]) * $aw / .size[0] | floor), (($y - .at[1]) * $ah / .size[1] | floor)] | "\(.[0]) \(.[1])"' <<<"$win")

if $dry; then
  echo "pointer $cx,$cy  window $(jq -r '"\(.class) at \(.at[0]),\(.at[1]) size \(.size[0])x\(.size[1])"' <<<"$win")  android ${aw}x${ah}  tap $ax,$ay"
  exit 0
fi
adb -s "$target" shell input touchscreen tap "$ax" "$ay" >/dev/null 2>&1 || fail "Android refused the tap"
