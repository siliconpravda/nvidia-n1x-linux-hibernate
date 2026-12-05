#!/usr/bin/env bash
# Surface Laptop Ultra: keyboard backlight (HID 045E:0CC7, MSHW0794).
# The kernel has no driver for the keyboard's backlight reports, so no LED appears.
# This installs a small root daemon that bridges hidraw <-> uleds and creates
# /sys/class/leds/surface::kbd_backlight, which UPower/GNOME pick up.
# It also installs the DKMS module surface_kbd_led (a uleds variant with
# brightness_hw_changed), so Fn+F5 changes show GNOME's keyboard-backlight OSD.
#
#   sudo bash fix-kbd-backlight.sh            install / repair (idempotent)
#   bash fix-kbd-backlight.sh --status        verification report (non-root ok)
#   sudo bash fix-kbd-backlight.sh --uninstall
set -Eeuo pipefail

PROG="$(basename "$0")"
HERE="$(dirname "$(readlink -f "$0")")"
SRC="$HERE/src/kbd-backlight/surface-kbd-backlight"
DAEMON=/usr/local/sbin/surface-kbd-backlight
UNIT_NAME=surface-kbd-backlight.service
UNIT=/etc/systemd/system/$UNIT_NAME
MODLOAD=/etc/modules-load.d/surface-kbd-backlight.conf
LED=/sys/class/leds/surface::kbd_backlight
KMOD_NAME=surface-kbd-led
KMOD_VER=1.0
KMOD_SRC="$HERE/src/kbd-backlight/$KMOD_NAME-$KMOD_VER"
KMOD_DST=/usr/src/$KMOD_NAME-$KMOD_VER
BACKUP_DIR=/var/backups/surface-fix/kbd-backlight-$(date +%Y%m%d-%H%M%S)

say()  { printf '%s\n' "$*"; }
ok()   { printf '  [ok]   %s\n' "$*"; }
bad()  { printf '  [FAIL] %s\n' "$*"; }
info() { printf '  [..]   %s\n' "$*"; }
need_root() { [[ $EUID -eq 0 ]] || { echo "$PROG: needs root: sudo bash $0 $*" >&2; exit 1; }; }

usage() {
  cat <<EOF
Usage: $PROG [--install | --status | --uninstall | --help]
  --install    (default) install daemon, unit, uleds autoload; enable, live-test, restart upower
  --status     show daemon/LED/UPower state (works as non-root)
  --uninstall  stop+disable service, remove installed files, restart upower
Backups of overwritten files go to /var/backups/surface-fix/kbd-backlight-<timestamp>/
EOF
}

# install SRC-CONTENT (from file or stdin) to DEST, backing up a differing old copy
put_file() { # put_file <tmpfile> <dest> <mode>
  local tmp="$1" dest="$2" mode="$3"
  if [[ -e "$dest" ]] && cmp -s "$tmp" "$dest"; then
    chmod "$mode" "$dest"; info "unchanged: $dest"; return 0
  fi
  if [[ -e "$dest" ]]; then
    mkdir -p "$BACKUP_DIR"; cp -a -- "$dest" "$BACKUP_DIR/"; info "backed up old $dest"
  fi
  install -D -m "$mode" "$tmp" "$dest"; ok "installed $dest"
}

write_unit() {
  cat <<EOF
[Unit]
Description=Surface Laptop Ultra keyboard backlight LED (HID 045E:0CC7 -> uleds surface::kbd_backlight)
# Installed by $HERE/$PROG. Remove with: sudo bash $HERE/$PROG --uninstall
ConditionPathExists=/sys/bus/hid/devices
After=systemd-udevd.service
# Have the LED present before UPower enumerates keyboard backlights at boot.
Before=upower.service

[Service]
Type=simple
# surface_kbd_led (DKMS, gives the OSD) is preferred; plain uleds is the fallback
ExecStartPre=-/usr/sbin/modprobe surface_kbd_led
ExecStartPre=/usr/sbin/modprobe uleds
ExecStart=$DAEMON
# Wait (max 5 s) for the LED so Before=upower.service is meaningful. '+' = unsandboxed.
ExecStartPost=+/bin/sh -c 'i=0; while [ \$\$i -lt 50 ] && [ ! -e $LED ]; do sleep 0.1; i=\$\$((i+1)); done; exit 0'
Restart=always
RestartSec=3
# ProtectSystem=strict keeps /dev, /proc and /sys writable (systemd.exec(5)); the
# daemon needs /dev/hidraw*, /dev/surface_kbd_led or /dev/uleds and $LED/brightness. Do NOT add
# PrivateDevices=, DevicePolicy= or ProtectKernelTunables= here.
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
NoNewPrivileges=yes

[Install]
WantedBy=multi-user.target
EOF
}

restart_upower() {
  if systemctl is-active --quiet upower.service; then
    systemctl restart upower.service && ok "restarted upower" || bad "upower restart failed"
  else
    info "upower not running (it is D-Bus activated; GNOME will start it)"
  fi
}

install_kmod() {
  # DKMS module surface_kbd_led; failure is not fatal (the daemon falls back to uleds)
  if ! command -v dkms >/dev/null; then bad "dkms missing: no OSD module (apt install dkms)"; return 0; fi
  [[ -d "$KMOD_SRC" ]] || { bad "missing $KMOD_SRC"; return 0; }
  if [[ -d "$KMOD_DST" ]] && diff -rq "$KMOD_SRC" "$KMOD_DST" >/dev/null 2>&1 \
     && dkms status -m "$KMOD_NAME" -v "$KMOD_VER" -k "$(uname -r)" 2>/dev/null | grep -q installed; then
    info "unchanged: DKMS $KMOD_NAME/$KMOD_VER"
  else
    dkms remove -m "$KMOD_NAME" -v "$KMOD_VER" --all >/dev/null 2>&1 || true
    rm -rf -- "$KMOD_DST"; cp -r -- "$KMOD_SRC" "$KMOD_DST"
    if dkms add -m "$KMOD_NAME" -v "$KMOD_VER" >/dev/null && dkms install -m "$KMOD_NAME" -v "$KMOD_VER" -k "$(uname -r)" >/dev/null; then
      ok "DKMS $KMOD_NAME/$KMOD_VER installed (rebuilt automatically for new kernels)"
    else
      bad "DKMS build of $KMOD_NAME failed; using plain uleds (no OSD)"; return 0
    fi
  fi
  # replace a running plain-uleds setup: the service is restarted afterwards
  if [[ ! -d /sys/module/surface_kbd_led ]]; then
    systemctl stop "$UNIT_NAME" 2>/dev/null || true
    modprobe surface_kbd_led && ok "surface_kbd_led loaded" || bad "could not load surface_kbd_led"
  fi
}

do_install() {
  need_root --install
  [[ -r "$SRC" ]] || { echo "$PROG: missing $SRC" >&2; exit 1; }
  [[ -x /usr/bin/python3 ]] || { echo "$PROG: /usr/bin/python3 missing" >&2; exit 1; }
  modinfo uleds >/dev/null 2>&1 || { echo "$PROG: kernel $(uname -r) has no uleds module" >&2; exit 1; }
  # global (not local): the EXIT trap runs after this function returns, under set -u
  TMPD="$(mktemp -d)"; trap 'rm -rf -- "${TMPD:-}"' EXIT
  local tmp="$TMPD"

  say "== installing keyboard backlight daemon =="
  cp "$SRC" "$tmp/daemon"; put_file "$tmp/daemon" "$DAEMON" 0755
  write_unit > "$tmp/unit"; put_file "$tmp/unit" "$UNIT" 0644
  printf '# surface keyboard backlight (%s)\nsurface_kbd_led\nuleds\n' "$PROG" > "$tmp/mod"; put_file "$tmp/mod" "$MODLOAD" 0644

  install_kmod
  modprobe uleds
  systemctl daemon-reload
  systemctl enable --quiet "$UNIT_NAME"
  systemctl restart "$UNIT_NAME"
  ok "service enabled and (re)started"

  local i
  for i in $(seq 1 30); do [[ -e "$LED/brightness" ]] && break; sleep 0.5; done
  if [[ ! -e "$LED/brightness" ]]; then
    bad "LED $LED did not appear. Daemon log:"
    journalctl -b -u "$UNIT_NAME" --no-pager -n 30 || true
    exit 1
  fi
  ok "LED present: $LED (max_brightness=$(cat "$LED/max_brightness"))"

  say "== live test: backlight changes for 2 s (max, or off if already max), then back =="
  local orig max test; orig="$(cat "$LED/brightness")"; max="$(cat "$LED/max_brightness")"
  test=$max; [[ "$orig" == "$max" ]] && test=0   # make the change visible either way
  echo "$test" > "$LED/brightness"; sleep 2
  echo "$orig" > "$LED/brightness"; sleep 0.5
  journalctl -b -u "$UNIT_NAME" --no-pager -n 4 -o cat || true
  ok "restored brightness to $orig"

  restart_upower
  sleep 1
  show_status
  say ""
  say "Done. Did the keyboard backlight change for ~2 s? If yes, it works."
  say "Use GNOME Settings/Quick Settings or 'brightnessctl -d surface::kbd_backlight set N' (0..$max)."
  say "The Fn backlight key is handled by keyboard firmware; the daemon resyncs sysfs every ~10 s."
  say "No reboot needed. Backups (if any): $BACKUP_DIR"
}

do_uninstall() {
  need_root --uninstall
  systemctl disable --now "$UNIT_NAME" >/dev/null 2>&1 || true
  rm -f "$UNIT" "$DAEMON" "$MODLOAD"
  systemctl daemon-reload
  systemctl reset-failed "$UNIT_NAME" >/dev/null 2>&1 || true
  modprobe -r uleds 2>/dev/null || true
  modprobe -r surface_kbd_led 2>/dev/null || true
  dkms remove -m "$KMOD_NAME" -v "$KMOD_VER" --all >/dev/null 2>&1 || true
  rm -rf -- "$KMOD_DST"
  restart_upower
  ok "removed $UNIT, $DAEMON, $MODLOAD"
  say "Backups (from earlier installs) remain in /var/backups/surface-fix/."
}

show_status() {
  say "== keyboard backlight status =="
  local hr
  hr="$(grep -l 'HID_ID=0018:0000045E:00000CC7' /sys/class/hidraw/*/device/uevent 2>/dev/null | head -1 | cut -d/ -f5 || true)"
  [[ -n "$hr" ]] && ok "keyboard hidraw: /dev/$hr" || bad "keyboard hidraw 045E:0CC7 not found"
  [[ -x "$DAEMON" ]] && ok "daemon installed: $DAEMON" || bad "daemon not installed"
  if [[ -x "$DAEMON" && -r "$SRC" ]] && ! cmp -s "$SRC" "$DAEMON"; then info "installed daemon differs from $SRC (re-run install)"; fi
  [[ -f "$UNIT" ]] && ok "unit: $UNIT" || bad "unit missing"
  [[ -f "$MODLOAD" ]] && ok "uleds autoload: $MODLOAD" || bad "uleds autoload missing"
  if [[ -d /sys/module/surface_kbd_led ]]; then
    ok "surface_kbd_led loaded (OSD support)"
  else
    [[ -d /sys/module/uleds ]] && info "plain uleds in use: no on-screen indicator for Fn+F5" || bad "neither surface_kbd_led nor uleds loaded"
  fi
  dkms status -m "$KMOD_NAME" 2>/dev/null | sed 's/^/  dkms: /' || true
  [[ -e "$LED/brightness_hw_changed" ]] && ok "LED has brightness_hw_changed (GNOME OSD on Fn+F5)"
  say "  service: enabled=$(systemctl is-enabled "$UNIT_NAME" 2>/dev/null || true) active=$(systemctl is-active "$UNIT_NAME" 2>/dev/null || true)"
  if [[ -e "$LED/brightness" ]]; then
    ok "LED $LED brightness=$(cat "$LED/brightness")/$(cat "$LED/max_brightness")"
  else
    bad "LED $LED missing"
  fi
  local up
  up="$(gdbus call --system -d org.freedesktop.UPower -o /org/freedesktop/UPower \
        -m org.freedesktop.UPower.EnumerateKbdBacklights 2>/dev/null || true)"
  if [[ "$up" == *KbdBacklight* ]]; then
    ok "UPower sees a keyboard backlight: $up"
  else
    bad "UPower lists no keyboard backlight ($up) - fix: sudo systemctl restart upower"
  fi
  say "  recent daemon log:"
  journalctl -b -u "$UNIT_NAME" --no-pager -n 5 -o cat 2>/dev/null | sed 's/^/    /' || true
}

case "${1:---install}" in
  --install|install|apply) do_install ;;
  --status|--check|status|check) show_status ;;
  --uninstall|uninstall|undo) do_uninstall ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
