#!/bin/bash
# Root side of Andromarchy, run through pkexec. It only does what a user cannot:
# start or stop the Waydroid container, look inside Android, open Android's
# input pipes to adb for macro playback, and reinstall libhoudini into the
# Waydroid images.
set -u

netcheck() {
  if ! waydroid shell -- true >/dev/null 2>&1; then
    echo '{"reachable":false}'
    return
  fi
  local network=false internet=false dns=false
  waydroid shell -- dumpsys connectivity 2>/dev/null | grep -m1 'Active default network' | grep -qv 'none' && network=true
  waydroid shell -- ping -c1 -W3 1.1.1.1 >/dev/null 2>&1 && internet=true
  waydroid shell -- ping -c1 -W3 google.com >/dev/null 2>&1 && dns=true
  echo "{\"reachable\":true,\"network\":$network,\"internet\":$internet,\"dns\":$dns}"
}

# Waydroid shows Android a hardware keyboard, so Android hides its on-screen keyboard;
# text fields that wait for it (Unity games such as EA's age prompt) then get no keys.
# show_ime_with_hard_keyboard brings it back. It applies at once, no restart needed.
keyboard() {
  case "$1" in get|on|off) ;; *) echo "keyboard takes get, on or off" >&2; exit 2 ;; esac
  if ! waydroid shell -- true >/dev/null 2>&1; then
    echo '{"reachable":false}'
    return
  fi
  case "$1" in
    on)  waydroid shell -- settings put secure show_ime_with_hard_keyboard 1 >/dev/null 2>&1 || exit 1 ;;
    off) waydroid shell -- settings put secure show_ime_with_hard_keyboard 0 >/dev/null 2>&1 || exit 1 ;;
  esac
  local show ime
  show=$(waydroid shell -- settings get secure show_ime_with_hard_keyboard 2>/dev/null | tr -d '\r\n')
  ime=$(waydroid shell -- settings get secure default_input_method 2>/dev/null | tr -d '\r\n')
  [ "$ime" = null ] && ime=""
  local show_json=false
  [ "$show" = 1 ] && show_json=true
  # The input method name comes from Android: jq quotes it.
  jq -n -c --argjson show "$show_json" --arg ime "$ime" '{reachable:true, show:$show, ime:$ime}'
}

# waydroid_script runs as root here, so only the commit the README pins is accepted:
# a branch that moved after review would otherwise run unreviewed code.
WAYDROID_SCRIPT_COMMIT=48dbfaf34a6ddbe78688c530f9ba1c26522aafb2

# waydroid_script only ships libhoudini for the Android versions Waydroid images use.
houdini() {
  local dir="$1" version="$2"
  case "$version" in 11|13) ;; *) echo "libhoudini needs Android 11 or 13, this image runs Android ${version:-unknown}" >&2; exit 1 ;; esac
  [ -f "$dir/main.py" ] && [ -x "$dir/venv/bin/python" ] || { echo "waydroid_script not found in $dir" >&2; exit 1; }
  local head
  head=$(git -c safe.directory="$dir" -C "$dir" rev-parse HEAD 2>/dev/null)
  [ "$head" = "$WAYDROID_SCRIPT_COMMIT" ] ||
    { echo "waydroid_script must be at commit ${WAYDROID_SCRIPT_COMMIT:0:12} (found ${head:0:12})" >&2; exit 1; }
  git -c safe.directory="$dir" -C "$dir" diff --quiet HEAD 2>/dev/null ||
    { echo "waydroid_script has local changes; check out ${WAYDROID_SCRIPT_COMMIT:0:12} cleanly" >&2; exit 1; }
  cd "$dir" && "$dir/venv/bin/python" -W ignore main.py -a "$version" install libhoudini
}

# With binder built into the kernel (Rust Binder, as in linux-omarchy 7.2.8), Waydroid's
# binderfs nodes are born 0600 root and have no sysfs entry for Android's ueventd to open
# up, so every Android service aborts on its first binder call. Create them under the
# names Waydroid looks for first, 0666 as Android expects; Waydroid then finds them in
# place and leaves them alone. The binder_linux module makes its own nodes: skip it.
binder_nodes() {
  grep -qw binder /proc/filesystems || return 0
  [ -d /sys/module/binder_linux ] && return 0
  if ! mountpoint -q /dev/binderfs; then
    mkdir -p /dev/binderfs && mount -t binder binder /dev/binderfs || return 1
  fi
  python3 -I - <<'EOF' || return 1
import errno, fcntl, struct
BINDER_CTL_ADD = (3 << 30) | (264 << 16) | (98 << 8) | 1
with open("/dev/binderfs/binder-control", "rb") as control:
    for node in ("anbox-binder", "anbox-vndbinder", "anbox-hwbinder"):
        try:
            fcntl.ioctl(control.fileno(), BINDER_CTL_ADD, struct.pack("256sII", node.encode(), 0, 0))
        except OSError as e:
            if e.errno != errno.EEXIST:
                raise
EOF
  local node
  for node in anbox-binder anbox-vndbinder anbox-hwbinder; do
    chmod 0666 "/dev/binderfs/$node" && ln -sfn "/dev/binderfs/$node" "/dev/$node" || return 1
  done
}

# Macro playback writes into the pipes Waydroid feeds Android's input with. They come
# back closed with every Android session, and only the system user may write to them.
# Giving them to the shell group lets adb reach them and keeps Android's apps out.
open_input() {
  waydroid shell -- sh -c 'chgrp shell /dev/input/wl_*_events && chmod 0660 /dev/input/wl_*_events'
}

# The container can be left disabled at boot (its binder module can spin kswapd),
# so the widget starts it on demand and can stop it once Android is shut down.
container() {
  case "$1" in
    start) binder_nodes && systemctl start waydroid-container.service ;;
    stop) systemctl stop waydroid-container.service ;;
    *) echo "container takes start or stop" >&2; exit 2 ;;
  esac
}

case "${1:-}" in
  container) container "${2:-}" ;;
  netcheck) netcheck ;;
  input) open_input ;;
  keyboard) keyboard "${2:-}" ;;
  houdini)  houdini "${2:?waydroid_script directory}" "${3:?Android version}" ;;
  *) echo "usage: $0 container start|stop|netcheck|input|keyboard get|on|off|houdini <waydroid_script dir> <android version>" >&2; exit 2 ;;
esac
