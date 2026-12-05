#!/usr/bin/env bash
#===============================================================================
#  fix-micmute-key.sh  -  Surface Laptop Ultra: make the Fn mic-mute key work
#
#  WHY IT IS BROKEN
#    The keyboard (MSHW0794, HID 045E:0CC7, I2C) sends the mic-mute key as the
#    Windows 11 "Call Mute Toggle" usage (HID Generic Desktop 0x00E1, report
#    0x5E, own application collection). The kernel has no mapping for that
#    usage, so hid-input falls back to BTN_0 on a separate event node. udev then
#    does not tag that node as a keyboard (no ID_INPUT_KEY), libinput ignores
#    it, and GNOME never sees a key press: no mute/unmute OSD.
#
#  WHAT THIS SCRIPT INSTALLS
#    /etc/udev/hwdb.d/61-surface-ultra-micmute.hwdb
#      KEYBOARD_KEY_100e1=f20   (scancode = page<<16 | usage; F20 is what
#                                xkb/GNOME treat as XF86AudioMicMute, the same
#                                convention systemd's own 60-keyboard.hwdb uses)
#    then rebuilds the hwdb and re-announces the input node, so GNOME picks
#    it up without a reboot (a reboot or log out/in also does it).
#
#  USAGE
#    sudo bash fix-micmute-key.sh              install (idempotent)
#    bash fix-micmute-key.sh --status          check
#    sudo bash fix-micmute-key.sh --uninstall  remove
#===============================================================================
set -Eeuo pipefail

HWDB=/etc/udev/hwdb.d/61-surface-ultra-micmute.hwdb
MATCH='evdev:input:b0018v045Ep0CC7*'
SCAN=100e1
KEY_F20=190
MODE=install

case "${1:-}" in
  ""|--install|install) MODE=install ;;
  --status|status|--check) MODE=status ;;
  --uninstall|uninstall|--undo) MODE=uninstall ;;
  -h|--help) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) echo "unknown option: $1" >&2; exit 2 ;;
esac

ok()   { printf '  [ OK ] %s\n' "$*"; }
bad()  { printf '  [FAIL] %s\n' "$*"; }
info() { printf '  [INFO] %s\n' "$*"; }

# the event node(s) of the keyboard whose key capabilities are BTN_0 or F20 only:
# that is the Call-Mute collection
micmute_nodes() {
  local e d
  for e in /sys/class/input/event*; do
    d=$e/device
    [[ $(cat "$d/id/vendor" 2>/dev/null) == 045e && $(cat "$d/id/product" 2>/dev/null) == 0cc7 ]] || continue
    case "$(cat "$d/modalias")" in
      *-e0,1,4,k100,ram4,lsfw|*-e0,1,4,kBE,ram4,lsfw|*-e0,1,4,kBE,100,ram4,lsfw) echo "/dev/input/${e##*/}" ;;
    esac
  done
}

has_bit() { # has_bit <bitmap words from sysfs> <bit>
  python3 -I -c '
import sys
w=sys.argv[1].split(); b=int(sys.argv[2])
v=0
for x in w: v=(v<<64)|int(x,16)
sys.exit(0 if v>>b&1 else 1)' "$1" "$2"
}

status() {
  echo "== mic-mute key =="
  if [[ -f $HWDB ]]; then ok "$HWDB installed"; else bad "$HWDB missing"; fi
  local n found=0
  for n in $(micmute_nodes); do
    found=1
    local s=/sys/class/input/${n##*/}/device
    if has_bit "$(cat "$s/capabilities/key")" $KEY_F20; then
      ok "$n emits KEY_F20 (mic mute)"
    else
      bad "$n still emits BTN_0 (not remapped)"
    fi
    if udevadm info "$n" | grep -q 'ID_INPUT_KEY=1'; then
      ok "$n tagged ID_INPUT_KEY (GNOME/libinput will use it)"
    else
      bad "$n not tagged ID_INPUT_KEY (ignored by GNOME)"
    fi
  done
  ((found)) || bad "Call-Mute input node of the keyboard not found"
  echo "  Test: press the mic-mute key; the GNOME mic OSD should appear."
  echo "        Raw check: sudo evtest  (pick the 045E:0CC7 node without a name suffix)"
}

need_root() { [[ $EUID -eq 0 ]] || { echo "run as root: sudo bash $0 ${1:-}" >&2; exit 1; }; }

reannounce() {
  systemd-hwdb update
  local n
  for n in $(micmute_nodes); do
    # change: re-run the keyboard builtin (applies/clears the keycode) and input_id;
    # add: let libinput in the running session open (or drop) the node.
    udevadm trigger --action=change --settle "$n"
    udevadm trigger --action=add --settle "$n"
  done
}

case $MODE in
  status) status ;;
  install)
    need_root
    tmp=$(mktemp)
    cat > "$tmp" <<EOF
# Surface Laptop Ultra keyboard (MSHW0794, HID 045E:0CC7 over I2C):
# Fn mic-mute key = HID Generic Desktop "Call Mute Toggle" (0x01:0x00E1),
# unmapped by the kernel (falls back to BTN_0). Map it to F20 = XF86AudioMicMute.
# Installed by fix-micmute-key.sh; remove with: sudo bash fix-micmute-key.sh --uninstall
$MATCH
 KEYBOARD_KEY_$SCAN=f20
EOF
    install -D -m 0644 "$tmp" "$HWDB"; rm -f "$tmp"
    ok "installed $HWDB"
    reannounce
    echo; status
    ;;
  uninstall)
    need_root
    rm -f "$HWDB" && ok "removed $HWDB"
    systemd-hwdb update
    info "reboot to restore the original BTN_0 mapping"
    ;;
esac
