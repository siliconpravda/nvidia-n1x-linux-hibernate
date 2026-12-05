#!/usr/bin/env bash
#===============================================================================
#  fix-audio.sh  -  Surface Laptop Ultra (NVIDIA N1X / MT8901) internal audio
#
#  Makes the speakers (2x RT1320), the internal microphone array (RT1320 DMIC)
#  and the headphone jack / headset mic (RT721) work on Ubuntu linux-nvidia
#  7.0.0-1025-nvidia.
#
#  WHY IT IS BROKEN
#    SoundWire link 0 (mtk-soundwire, ACPI NVDA9100:00) never syncs: the
#    GPIO66/67 pads run at the 2 mA default but need 8 mA, so the kernel log
#    fills with "control bus clash" / parity errors, all peripherals stay
#    UNATTACHED, and the stock driver has no machine-table entry for this
#    laptop ("no card from this controller"). Only the HDMI card exists.
#
#  WHAT THIS SCRIPT INSTALLS
#    1. DKMS package n1x-surface-audio/1.0 (/usr/src/n1x-surface-audio-1.0):
#       - soundwire-mtk: Ubuntu's driver + Surface machine entry, installed
#         to /updates/dkms (wins over the in-tree copy; depmod search order).
#       - sdw_pad_drive: sets GPIO66/67 to 8 mA before soundwire_mtk loads.
#       A PRE_BUILD guard builds only for kernels whose stock soundwire-mtk
#       has the same srcversion as 7.0.0-1025-nvidia. Any other kernel keeps
#       the stock driver and gets a marker in /var/lib/n1x-surface-audio/.
#    2. /etc/modprobe.d/n1x-audio-sdw-pads.conf (softdep + 8 mA option)
#    3. UCM profile in /usr/share/alsa/ucm2/conf.d/mt8901-soundwir/
#       (speaker gain capped at -9 dB: no Realtek speaker protection on Linux)
#    4. /usr/local/sbin/n1x-sdw-settle + n1x-sdw-settle.service (enabled)
#    5. initramfs refresh, only if soundwire-mtk is inside the initramfs
#    6. live reload of the audio stack (falls back to "please reboot")
#
#  USAGE
#    sudo bash fix-audio.sh              install / repair (idempotent)
#    bash fix-audio.sh --status          verification report (root optional)
#    sudo bash fix-audio.sh --uninstall  revert everything this script did
#    bash fix-audio.sh --dry-run         show what would be done
#  OPTIONS
#    --no-live      do not reload drivers now (just reboot afterwards)
#    --force        skip the machine / kernel srcversion safety checks
#    --stage-to DIR only write the DKMS source tree into DIR (for build tests)
#    -h, --help     this text
#===============================================================================
set -Eeuo pipefail

PROG="$(basename "$0")"
SCRIPT_DIR="$(dirname "$(readlink -f "$0")")"
SRC="$SCRIPT_DIR/src/n1x-surface-audio-1.0"
UP="$SRC/upstream"
KREL="$(uname -r)"

PKG=n1x-surface-audio
PKGVER=1.0
DKMS_SRC="/usr/src/$PKG-$PKGVER"
REF_KREL=7.0.0-1025-nvidia
REF_SRCVERSION=B0EEB455101BC5E89D2E1B0
STATE_DIR=/var/lib/n1x-surface-audio
BACKUP_ROOT=/var/backups/surface-fix
MODPROBE_CONF=/etc/modprobe.d/n1x-audio-sdw-pads.conf
UCM_DIR=/usr/share/alsa/ucm2/conf.d/mt8901-soundwir
UCM_MAIN=MicrosoftCorporation-MicrosoftSurfaceLaptopUltra-124I00142T000M0000000.conf
UCM_HIFI=HiFi-surface-laptop-ultra.conf
SETTLE_BIN=/usr/local/sbin/n1x-sdw-settle
SETTLE_UNIT=/etc/systemd/system/n1x-sdw-settle.service
SDW_ACPI=/sys/bus/acpi/devices/NVDA9100:00
INTREE_REL=kernel/drivers/soundwire/mediatek

MODE=install
DRY=0
LIVE=1
FORCE=0
BACKUP_DIR=""
REBOOT_NEEDED=0
WARNINGS=0
CHANGED=()

usage() { awk '/^#={20}/ { n++; next } n == 1 { sub(/^# ?/, ""); print } n >= 2 { exit }' "$0"; }

while (($#)); do
  case "$1" in
    --install|--apply|install|apply) MODE=install ;;
    --status|--check|status|check|--diagnose) MODE=status ;;
    --uninstall|--undo|uninstall|undo) MODE=uninstall ;;
    --dry-run|-n) DRY=1 ;;
    --no-live) LIVE=0 ;;
    --force) FORCE=1 ;;
    --stage-to) MODE=stage; STAGE_DIR="${2:?--stage-to needs a directory}"; shift ;;
    -h|--help|help) usage; exit 0 ;;
    *) echo "$PROG: unknown option '$1' (try --help)" >&2; exit 2 ;;
  esac
  shift
done

# ---------------------------------------------------------------- helpers ----
if [[ -t 1 ]]; then C_G=$'\e[32m' C_Y=$'\e[33m' C_R=$'\e[31m' C_B=$'\e[1m' C_0=$'\e[0m'
else C_G="" C_Y="" C_R="" C_B="" C_0=""; fi
say()  { printf '%s\n' "$*"; }
ok()   { printf '  %s[ OK ]%s %s\n' "$C_G" "$C_0" "$*"; }
info() { printf '  [INFO] %s\n' "$*"; }
warn() { printf '  %s[WARN]%s %s\n' "$C_Y" "$C_0" "$*"; WARNINGS=$((WARNINGS + 1)); }
bad()  { printf '  %s[FAIL]%s %s\n' "$C_R" "$C_0" "$*"; }
section() { printf '\n%s== %s ==%s\n' "$C_B" "$*" "$C_0"; }
die()  { bad "$*"; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

# run a state-changing command (printed only in --dry-run)
run() {
  if ((DRY)); then printf '  [dry-run] %s\n' "$*"; return 0; fi
  "$@"
}

need_root() {
  ((DRY)) && return 0
  [[ $EUID -eq 0 ]] || die "this mode changes the system: run  sudo bash $0${1:+ $1}  (or add --dry-run)"
}

new_backup_dir() {
  [[ -n "$BACKUP_DIR" ]] && return 0
  BACKUP_DIR="$BACKUP_ROOT/fix-audio-$(date +%Y%m%d-%H%M%S)"
}

backup_file() {   # copy an existing file/dir into this run's backup dir
  local f="$1"
  [[ -e "$f" ]] || return 0
  new_backup_dir
  if ((DRY)); then printf '  [dry-run] back up %s -> %s\n' "$f" "$BACKUP_DIR"; return 0; fi
  mkdir -p "$BACKUP_DIR/$(dirname "${f#/}")"
  cp -a -- "$f" "$BACKUP_DIR/${f#/}"
}

# install_file SRC DST MODE: idempotent, backs up a differing existing file
install_file() {
  local src="$1" dst="$2" mode="$3"
  [[ -r "$src" ]] || die "missing source file $src"
  if [[ -f "$dst" ]] && cmp -s "$src" "$dst"; then
    if [[ "$(stat -c %a "$dst")" != "$mode" ]]; then run chmod "$mode" "$dst"; fi
    ok "up to date: $dst"
    return 0
  fi
  backup_file "$dst"
  run install -D -m "$mode" -o root -g root "$src" "$dst"
  CHANGED+=("$dst")
  ok "installed: $dst"
}

# kernel log of the current boot (dmesg needs root here; adm can use journal)
klog() {
  if [[ $EUID -eq 0 ]] && dmesg >/dev/null 2>&1; then dmesg 2>/dev/null
  elif have journalctl; then journalctl -k -b --no-pager -o cat 2>/dev/null || true
  else dmesg 2>/dev/null || true; fi
}

klog_since() {   # $1 = epoch seconds
  if have journalctl && journalctl -k -b --no-pager -o cat -n 1 >/dev/null 2>&1; then
    journalctl -k -b --no-pager -o cat --since "@$1" 2>/dev/null || true
  else
    klog
  fi
}

mt_card_index() {   # index of the MT8901 card, empty if none
  awk '/^ *[0-9]+ \[/ && /mt8901/ { print $1; exit }' /proc/asound/cards 2>/dev/null || true
}

# stock (in-tree) soundwire-mtk for kernel $1, also when dkms archived it
stock_module() {
  local k="$1" f
  for f in "/lib/modules/$k/$INTREE_REL"/soundwire-mtk.ko*; do
    [[ -f "$f" ]] && { echo "$f"; return 0; }
  done
  for f in /var/lib/dkms/"$PKG"/original_module/"$k"/*/soundwire-mtk.ko*; do
    [[ -f "$f" ]] && { echo "$f"; return 0; }
  done
  return 1
}

dkms_state() {   # prints e.g. "installed" / "built" / "added" / ""
  have dkms || return 0
  { dkms status -m "$PKG" -v "$PKGVER" -k "$1" 2>/dev/null || true; } \
    | awk -F': ' '/^'"$PKG"'\// { print $NF; exit }' | sed 's/ *(.*//'
}

invoking_user() {
  local u="${SUDO_USER:-}"
  [[ -z "$u" && $EUID -ne 0 ]] && u="$(id -un)"
  [[ "$u" == root ]] && u=""
  printf '%s' "$u"
}

as_user() {   # run a command in the invoking user's session environment
  local u uid
  u="$(invoking_user)"
  [[ -n "$u" ]] || return 1
  if [[ $EUID -ne 0 ]]; then "$@"; return; fi
  uid="$(id -u "$u")"
  runuser -u "$u" -- env XDG_RUNTIME_DIR="/run/user/$uid" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" "$@"
}

initrd_list() {   # list files of the initramfs for kernel $1
  local img="/boot/initrd.img-$1"
  [[ -r "$img" ]] || return 1
  if have lsinitramfs; then lsinitramfs "$img" 2>/dev/null
  elif have lsinitrd; then lsinitrd "$img" 2>/dev/null
  else return 1; fi
}

# ------------------------------------------------------- generated files ----
write_dkms_conf() {   # $1 = destination file
  cat > "$1" <<EOF
# n1x-surface-audio: Surface Laptop Ultra (NVIDIA N1X / MT8901) SoundWire audio.
# Installed by fix-audio.sh. soundwire-mtk = Ubuntu linux-nvidia $REF_KREL
# driver + Surface machine-table entry; sdw_pad_drive = 8 mA SoundWire pads.
PACKAGE_NAME="$PKG"
PACKAGE_VERSION="$PKGVER"

BUILT_MODULE_NAME[0]="soundwire-mtk"
BUILT_MODULE_LOCATION[0]="."
DEST_MODULE_LOCATION[0]="/updates/dkms"

BUILT_MODULE_NAME[1]="sdw_pad_drive"
BUILT_MODULE_LOCATION[1]="."
DEST_MODULE_LOCATION[1]="/updates/dkms"

MAKE[0]="make -C \${kernel_source_dir} M=\${dkms_tree}/\${PACKAGE_NAME}/\${PACKAGE_VERSION}/build modules"
CLEAN="make -C \${kernel_source_dir} M=\${dkms_tree}/\${PACKAGE_NAME}/\${PACKAGE_VERSION}/build clean"

# Build only where the stock driver is the one this copy was made from.
# Exit 77 = "skipped" for dkms autoinstall, the kernel keeps its stock driver.
PRE_BUILD="n1x-dkms-guard \${kernelver}"

AUTOINSTALL="yes"
EOF
}

write_guard() {   # $1 = destination file
  cat > "$1" <<'EOF'
#!/bin/sh
# n1x-dkms-guard <kernelver>  (dkms PRE_BUILD of n1x-surface-audio)
# The patched soundwire-mtk in this package is a full copy of one specific
# Ubuntu driver build. Only build it for kernels whose stock soundwire-mtk has
# the same srcversion; otherwise exit 77 (dkms: skipped) so the kernel keeps
# its own driver, and leave a marker explaining that the patch needs a rebase.
k="${1:-}"
pkg=n1x-surface-audio
state="${N1X_STATE_DIR:-/var/lib/n1x-surface-audio}"
here="$(dirname "$(readlink -f "$0")")"
expected="$(cat "$here/stock-srcversion" 2>/dev/null)"
[ -n "$k" ] || { echo "n1x-dkms-guard: no kernel version given" >&2; exit 1; }

stock=""
for f in "/lib/modules/$k/kernel/drivers/soundwire/mediatek/"soundwire-mtk.ko* \
         "/var/lib/dkms/$pkg/original_module/$k/"*/soundwire-mtk.ko*; do
	[ -f "$f" ] && { stock="$f"; break; }
done

mkdir -p "$state" 2>/dev/null || true
rm -f "$state/NEEDS-REBASE-$k" "$state/SKIPPED-$k" 2>/dev/null || true

if [ -z "$stock" ]; then
	echo "n1x-dkms-guard: kernel $k has no stock soundwire-mtk module; skipping $pkg." >&2
	{
		echo "$(date -Is) kernel $k: no in-tree drivers/soundwire/mediatek/soundwire-mtk.ko*"
		echo "Nothing to replace; $pkg was not built for this kernel."
	} > "$state/SKIPPED-$k" 2>/dev/null || true
	exit 77
fi

have="$(modinfo -F srcversion "$stock" 2>/dev/null)"
if [ -n "$expected" ] && [ "$have" = "$expected" ]; then
	echo "n1x-dkms-guard: $k stock soundwire-mtk srcversion $have matches; building." >&2
	exit 0
fi

echo "n1x-dkms-guard: kernel $k ships a different soundwire-mtk ($have, expected $expected)." >&2
echo "n1x-dkms-guard: NOT building $pkg; this kernel keeps its stock driver." >&2
{
	echo "$(date -Is) kernel $k"
	echo "stock module : $stock"
	echo "srcversion   : $have"
	echo "expected     : $expected  (Ubuntu linux-nvidia 7.0.0-1025)"
	echo
	echo "The kernel's soundwire-mtk driver changed. The Surface machine-table"
	echo "patch (upstream/surface-ultra-mach.patch in /usr/src/$pkg-*) must be"
	echo "rebased onto this kernel's drivers/soundwire/mediatek source, or the"
	echo "new kernel may already support the Surface Laptop Ultra. Internal audio"
	echo "on this kernel uses the stock driver (and no 8 mA pad fix) until then."
} > "$state/NEEDS-REBASE-$k" 2>/dev/null || true
exit 77
EOF
  chmod 755 "$1"
}

# stage the complete DKMS source tree into $1
stage_tree() {
  local d="$1"
  mkdir -p "$d"
  cp -a "$SRC/Kbuild" "$SRC/bus.h" "$SRC/sdw_pad_drive.c" "$d/"
  cp -a "$SRC/mediatek" "$d/"
  # keep upstream/ for reference (patch, UCM, settle); it is not built
  cp -a "$UP" "$d/"
  printf '%s\n' "$REF_SRCVERSION" > "$d/stock-srcversion"
  write_dkms_conf "$d/dkms.conf"
  write_guard "$d/n1x-dkms-guard"
  chmod -R u=rwX,go=rX "$d"
  chmod 755 "$d/n1x-dkms-guard"
}

# ---------------------------------------------------------------- checks ----
preflight() {
  section "Pre-flight"
  local f prod
  for f in "$SRC/Kbuild" "$SRC/sdw_pad_drive.c" "$SRC/mediatek/mtk-sdw-mach.c" \
           "$UP/$UCM_MAIN" "$UP/$UCM_HIFI" "$UP/n1x-sdw-settle" \
           "$UP/n1x-sdw-settle.service" "$UP/n1x-audio-sdw-pads.conf"; do
    [[ -r "$f" ]] || die "missing source file: $f"
  done
  ok "sources present in $SRC"

  prod="$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)"
  if [[ "$prod" == *"Surface Laptop Ultra"* ]]; then ok "machine: $prod"
  elif ((FORCE)); then warn "machine is '$prod', not a Surface Laptop Ultra (--force given)"
  else die "machine is '$prod', not a Surface Laptop Ultra (use --force to override)"; fi

  if [[ -e "$SDW_ACPI" ]]; then ok "SoundWire controller NVDA9100:00 present"
  else warn "ACPI device NVDA9100:00 not found (wrong kernel or firmware?)"; fi

  local missing=()
  for f in dkms make modinfo modprobe depmod; do have "$f" || missing+=("$f"); done
  ((${#missing[@]} == 0)) || die "missing tools: ${missing[*]}  (sudo apt install dkms build-essential kmod)"
  [[ -d "/lib/modules/$KREL/build/include" ]] \
    || die "kernel headers for $KREL missing (sudo apt install linux-headers-$KREL)"
  ok "dkms, make and headers for $KREL available"

  local stock srcv
  if ! stock="$(stock_module "$KREL")"; then
    ((FORCE)) || die "no stock soundwire-mtk module for $KREL; this fix targets $REF_KREL"
    warn "no stock soundwire-mtk module for $KREL (--force given)"
    return 0
  fi
  srcv="$(modinfo -F srcversion "$stock" 2>/dev/null || true)"
  if [[ "$srcv" == "$REF_SRCVERSION" ]]; then
    ok "stock soundwire-mtk srcversion $srcv matches the patched copy ($REF_KREL)"
  elif ((FORCE)); then
    warn "stock soundwire-mtk srcversion is $srcv, expected $REF_SRCVERSION; the dkms guard will skip this kernel anyway"
  else
    die "stock soundwire-mtk on $KREL has srcversion '$srcv', expected $REF_SRCVERSION ($REF_KREL). The patched driver would be stale here. Boot $REF_KREL or rebase the patch."
  fi
}

# --------------------------------------------------------------- install ----
install_dkms() {
  section "DKMS package $PKG/$PKGVER"
  local tmp state
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  stage_tree "$tmp/$PKG-$PKGVER"

  if [[ -d "$DKMS_SRC" ]] && diff -rq "$tmp/$PKG-$PKGVER" "$DKMS_SRC" >/dev/null 2>&1; then
    ok "source tree up to date: $DKMS_SRC"
  else
    if [[ -n "$(dkms status -m "$PKG" -v "$PKGVER" 2>/dev/null)" ]]; then
      info "source changed: removing the old $PKG/$PKGVER build first"
      run dkms remove -m "$PKG" -v "$PKGVER" --all || true
    fi
    if [[ -d "$DKMS_SRC" ]]; then backup_file "$DKMS_SRC"; run rm -rf "$DKMS_SRC"; fi
    run cp -a "$tmp/$PKG-$PKGVER" "$DKMS_SRC"
    ((DRY)) || chown -R root:root "$DKMS_SRC"
    CHANGED+=("$DKMS_SRC")
    ok "staged $DKMS_SRC (includes upstream/ for reference)"
  fi
  rm -rf "$tmp"; trap - EXIT

  if [[ -z "$(dkms status -m "$PKG" -v "$PKGVER" 2>/dev/null)" ]]; then
    run dkms add -m "$PKG" -v "$PKGVER"
  fi

  state="$(dkms_state "$KREL")"
  if [[ "$state" == installed* ]]; then
    ok "already installed for $KREL"
  else
    info "building and installing for $KREL (takes about a minute)"
    if ((DRY)); then
      run dkms install -m "$PKG" -v "$PKGVER" -k "$KREL"
    else
      local rc=0
      dkms install -m "$PKG" -v "$PKGVER" -k "$KREL" || rc=$?
      if ((rc == 77)); then
        die "dkms guard skipped $KREL: see $STATE_DIR/NEEDS-REBASE-$KREL"
      elif ((rc != 0)); then
        die "dkms install failed (exit $rc). Log: /var/lib/dkms/$PKG/$PKGVER/build/make.log"
      fi
      CHANGED+=("dkms $PKG/$PKGVER for $KREL")
    fi
  fi

  ((DRY)) && return 0
  local path
  path="$(modinfo -k "$KREL" -n soundwire_mtk 2>/dev/null || true)"
  if [[ "$path" == */updates/dkms/* ]]; then ok "modprobe resolves soundwire_mtk to $path"
  else die "modprobe still resolves soundwire_mtk to '$path' (expected /updates/dkms/). Check depmod search order in /etc/depmod.d."; fi
  path="$(modinfo -k "$KREL" -n sdw_pad_drive 2>/dev/null || true)"
  [[ -n "$path" ]] && ok "sdw_pad_drive: $path" || die "sdw_pad_drive not found after install"

  # module signing: Ubuntu dkms signs with /var/lib/shim-signed/mok/MOK.priv if present
  local signer sb=""
  signer="$(modinfo -k "$KREL" -F signer soundwire_mtk 2>/dev/null || true)"
  have mokutil && sb="$(mokutil --sb-state 2>/dev/null | head -n1 || true)"
  if [[ -n "$signer" ]]; then ok "modules signed by: $signer"
  elif [[ "$sb" == *enabled* ]]; then
    warn "Secure Boot is enabled but the modules are unsigned: they will not load. Create/enroll a MOK (sudo update-secureboot-policy --new-key; --enroll-key) and re-run."
  else info "modules unsigned; fine because Secure Boot is ${sb:-not reported}"; fi
}

install_files() {
  section "Configuration, UCM profile, settle service"
  install_file "$UP/n1x-audio-sdw-pads.conf" "$MODPROBE_CONF" 644
  install_file "$UP/$UCM_MAIN" "$UCM_DIR/$UCM_MAIN" 644
  install_file "$UP/$UCM_HIFI" "$UCM_DIR/$UCM_HIFI" 644
  if [[ -e "$UCM_DIR/mt8901-soundwir.conf" ]]; then
    info "a generic $UCM_DIR/mt8901-soundwir.conf exists; the long-name file above takes precedence"
  fi
  if have dpkg && dpkg -S "$UCM_DIR/$UCM_MAIN" >/dev/null 2>&1; then
    warn "$UCM_DIR/$UCM_MAIN is now owned by a package; a package update may replace it"
  else
    info "UCM files are not owned by alsa-ucm-conf, updates leave them alone; '--status' verifies them"
  fi
  install_file "$UP/n1x-sdw-settle" "$SETTLE_BIN" 755
  install_file "$UP/n1x-sdw-settle.service" "$SETTLE_UNIT" 644
  run systemctl daemon-reload
  if systemctl is-enabled --quiet n1x-sdw-settle.service 2>/dev/null; then
    ok "n1x-sdw-settle.service enabled"
  else
    run systemctl enable n1x-sdw-settle.service
    CHANGED+=("enabled n1x-sdw-settle.service")
    ok "n1x-sdw-settle.service enabled"
  fi
}

refresh_initramfs() {   # only when soundwire-mtk is part of the initramfs
  section "initramfs"
  local list
  if ! list="$(initrd_list "$KREL")"; then
    if ((DRY)) && [[ $EUID -ne 0 ]]; then
      info "cannot read /boot/initrd.img-$KREL as non-root; a real run checks it"
    else
      warn "cannot list /boot/initrd.img-$KREL; skipping initramfs refresh"
    fi
    return 0
  fi
  if grep -qE '(^|/)soundwire[-_]mtk\.ko|(^|/)sdw_pad_drive\.ko' <<<"$list"; then
    info "soundwire-mtk is in the initramfs: regenerating it so it carries the patched module and the softdep"
    run update-initramfs -u -k "$KREL"
    CHANGED+=("initramfs $KREL")
  else
    ok "soundwire-mtk is not in the initramfs (loaded from disk); no refresh needed"
  fi
}

live_reload() {
  section "Applying without reboot"
  local loaded_srcv new_srcv
  loaded_srcv="$(cat /sys/module/soundwire_mtk/srcversion 2>/dev/null || true)"
  new_srcv="$(modinfo -k "$KREL" -F srcversion soundwire_mtk 2>/dev/null || true)"
  if [[ -n "$(mt_card_index)" && -n "$loaded_srcv" && "$loaded_srcv" == "$new_srcv" ]]; then
    ok "patched soundwire_mtk is loaded and the MT8901 card exists; nothing to reload"
    return 0
  fi
  if ((LIVE == 0)); then info "--no-live: skipping"; REBOOT_NEEDED=1; return 0; fi
  if ((DRY)); then
    run modprobe -r mt8901_acp_sdw_legacy_mach snd_soc_rt721_sdca snd_soc_rt1320_sdw
    run modprobe -r soundwire_mtk
    run modprobe -r sdw_pad_drive
    run modprobe sdw_pad_drive
    run modprobe soundwire_mtk
    return 0
  fi

  local t0 m
  t0="$(date +%s)"
  # users of the SoundWire bus first (codecs, machine driver), then the master
  for m in mt8901_acp_sdw_legacy_mach snd_soc_rt721_sdca snd_soc_rt1320_sdw; do
    [[ -d "/sys/module/$m" ]] || continue
    timeout 30 modprobe -r "$m" 2>/dev/null || warn "could not unload $m (in use?)"
  done
  # timeout: a wedged bus must not hang the script (reboot is the fallback)
  if [[ -d /sys/module/soundwire_mtk ]] && ! timeout 30 modprobe -r soundwire_mtk 2>/dev/null; then
    warn "soundwire_mtk is in use and cannot be unloaded live"
    REBOOT_NEEDED=1
    return 0
  fi
  ok "old SoundWire stack unloaded"
  # re-run the pad setup (pads keep the value, reloading is harmless)
  [[ -d /sys/module/sdw_pad_drive ]] && modprobe -r sdw_pad_drive 2>/dev/null || true
  if ! modprobe sdw_pad_drive; then
    warn "sdw_pad_drive failed to load (pinctrl NVDA9221:00 missing?) - see kernel log"
    REBOOT_NEEDED=1
  fi
  if ! modprobe soundwire_mtk; then
    warn "loading the patched soundwire_mtk failed"
    REBOOT_NEEDED=1
    return 0
  fi
  info "waiting up to 20 s for codecs to attach and the MT8901 card to register"
  local i
  for i in $(seq 1 20); do
    [[ -n "$(mt_card_index)" ]] && break
    sleep 1
  done
  local log
  log="$(klog_since "$t0")"
  grep -E 'sdw_pad_drive:' <<<"$log" | tail -n1 | sed 's/^/         kernel: /' || true
  grep -E 'registered SoundWire machine|no card from this controller' <<<"$log" | tail -n2 | sed 's/^/         kernel: /' || true
  if [[ -n "$(mt_card_index)" ]]; then
    ok "MT8901 card is up: card $(mt_card_index)"
    if systemctl is-enabled --quiet n1x-sdw-settle.service 2>/dev/null; then
      info "running n1x-sdw-settle once (link reset for jack detection)"
      timeout 90 systemctl restart n1x-sdw-settle.service || warn "n1x-sdw-settle did not finish cleanly"
    fi
  else
    warn "no MT8901 card after 20 s (live reload is not always clean after the bus has been stuck)"
    REBOOT_NEEDED=1
  fi
}

restart_user_audio() {
  section "PipeWire"
  local u
  u="$(invoking_user)"
  if [[ -z "$u" ]]; then info "no SUDO_USER: restart your session audio yourself: systemctl --user restart wireplumber pipewire pipewire-pulse"; return 0; fi
  if ((DRY)); then run systemctl --user -M "$u@" restart wireplumber pipewire pipewire-pulse; return 0; fi
  if systemctl --user -M "$u@" restart wireplumber pipewire pipewire-pulse 2>/dev/null; then
    ok "restarted wireplumber/pipewire for $u"
  else
    info "could not restart PipeWire for $u (not logged in?); it picks the card up on next login"
  fi
}

do_install() {
  need_root
  ((DRY)) && say "${C_B}DRY RUN: nothing will be changed${C_0}"
  preflight
  install_dkms
  install_files
  refresh_initramfs
  live_reload
  restart_user_audio
  if ((DRY == 0)); then mkdir -p "$STATE_DIR"; date -Is > "$STATE_DIR/installed"; fi

  section "Summary"
  if ((${#CHANGED[@]})); then
    say "Changed:"; printf '  - %s\n' "${CHANGED[@]}"
  else
    say "Nothing changed (already installed)."
  fi
  [[ -n "$BACKUP_DIR" ]] && say "Backups of replaced files: $BACKUP_DIR"
  say ""
  say "SAFETY: the RT1320 speaker amp gain is capped at -9 dB in the UCM profile"
  say "        ($UCM_DIR/$UCM_HIFI) because Linux loads no Realtek speaker"
  say "        protection/calibration. Do NOT remove that cap or raise the"
  say "        'rt1320-* FU21 Playback Volume' controls: the speakers can be damaged."
  say ""
  if ((REBOOT_NEEDED)); then
    say "${C_Y}NEXT: reboot, then run:  bash $0 --status${C_0}"
  elif ((DRY)); then
    say "Dry run finished. Run for real with:  sudo bash $0"
  else
    say "${C_G}Audio should work now.${C_0} Check with:  bash $0 --status"
    say "If the speakers/jack are still missing in Settings > Sound, reboot once."
  fi
  say "Future kernels: dkms rebuilds automatically if their soundwire-mtk is unchanged;"
  say "otherwise see $STATE_DIR/NEEDS-REBASE-<kernel>. Revert: sudo bash $0 --uninstall"
}

# ------------------------------------------------------------- uninstall ----
do_uninstall() {
  need_root --uninstall
  ((DRY)) && say "${C_B}DRY RUN: nothing will be changed${C_0}"
  section "Removing $PKG"
  local had_initrd=0 list
  if list="$(initrd_list "$KREL")" && grep -qE '(^|/)soundwire[-_]mtk\.ko|(^|/)sdw_pad_drive\.ko' <<<"$list"; then
    had_initrd=1
  fi
  if have dkms && [[ -n "$(dkms status -m "$PKG" -v "$PKGVER" 2>/dev/null)" ]]; then
    # dkms restores the archived in-tree soundwire-mtk on removal
    run dkms remove -m "$PKG" -v "$PKGVER" --all
    ok "dkms package removed (stock soundwire-mtk restored)"
  else
    ok "dkms package not registered"
  fi
  if [[ -d "$DKMS_SRC" ]]; then run rm -rf "$DKMS_SRC"; ok "removed $DKMS_SRC"; fi
  if ! stock_module "$KREL" >/dev/null; then
    warn "stock soundwire-mtk for $KREL is missing; reinstall it with: sudo apt install --reinstall linux-modules-$KREL"
  fi

  if systemctl is-enabled --quiet n1x-sdw-settle.service 2>/dev/null; then
    run systemctl disable n1x-sdw-settle.service
  fi
  local f
  for f in "$SETTLE_UNIT" "$SETTLE_BIN" "$MODPROBE_CONF" "$UCM_DIR/$UCM_MAIN" "$UCM_DIR/$UCM_HIFI"; do
    if [[ -e "$f" ]]; then run rm -f "$f"; ok "removed $f"; fi
  done
  if [[ -d "$UCM_DIR" ]] && [[ -z "$(ls -A "$UCM_DIR" 2>/dev/null)" ]]; then run rmdir "$UCM_DIR"; fi
  run systemctl daemon-reload
  run depmod -a "$KREL"
  ((had_initrd)) && run update-initramfs -u -k "$KREL"
  run rm -rf "$STATE_DIR"

  section "Summary"
  say "Removed everything this script installed. Backups (if any) stay in $BACKUP_ROOT/."
  say "The running kernel may still have the patched driver loaded: reboot to return"
  say "to the stock (non-working) audio state."
}

# ---------------------------------------------------------------- status ----
do_status() {
  local k state path srcv stock="" rc=0 out=""
  [[ $EUID -ne 0 ]] && say "(not root: some details hidden; run with sudo for the full report)"

  section "DKMS"
  if have dkms; then
    local st
    st="$(dkms status -m "$PKG" 2>/dev/null || true)"
    [[ -n "$st" ]] && printf '  %s\n' "$st" || { bad "$PKG not registered with dkms"; rc=1; }
  else bad "dkms not installed"; rc=1; fi
  state="$(dkms_state "$KREL")"
  [[ "$state" == installed* ]] && ok "$PKG/$PKGVER installed for running kernel $KREL" \
    || { bad "$PKG/$PKGVER not installed for $KREL (state: ${state:-none})"; rc=1; }
  for f in "$STATE_DIR"/NEEDS-REBASE-* "$STATE_DIR"/SKIPPED-*; do
    [[ -e "$f" ]] || continue
    k="${f##*/}"
    case "$k" in NEEDS-REBASE-*) warn "$k: dkms skipped that kernel, its soundwire-mtk changed (see $f)" ;;
                 *) info "$k: that kernel has no soundwire-mtk, nothing to patch" ;; esac
  done

  section "soundwire-mtk module"
  path="$(modinfo -n soundwire_mtk 2>/dev/null || true)"
  srcv="$(modinfo -F srcversion soundwire_mtk 2>/dev/null || true)"
  say "  modprobe resolves to : ${path:-<none>} (srcversion ${srcv:-?})"
  [[ "$path" == */updates/dkms/* ]] && ok "patched copy wins over the in-tree module" \
    || { bad "in-tree module would be loaded"; rc=1; }
  if stock="$(stock_module "$KREL")"; then
    say "  stock module         : $stock (srcversion $(modinfo -F srcversion "$stock" 2>/dev/null || echo ?), expected $REF_SRCVERSION)"
  fi
  if [[ -r /sys/module/soundwire_mtk/srcversion ]]; then
    local ls; ls="$(cat /sys/module/soundwire_mtk/srcversion)"
    if [[ "$ls" == "$srcv" && "$path" == */updates/dkms/* ]]; then ok "loaded soundwire_mtk is the patched one ($ls)"
    elif [[ -n "$stock" && "$ls" == "$(modinfo -F srcversion "$stock" 2>/dev/null)" ]]; then bad "loaded soundwire_mtk is the STOCK one ($ls)"; rc=1
    else warn "loaded soundwire_mtk srcversion $ls"; fi
  else
    bad "soundwire_mtk not loaded"; rc=1
  fi
  [[ -d /sys/module/sdw_pad_drive ]] && ok "sdw_pad_drive loaded" || { bad "sdw_pad_drive not loaded"; rc=1; }

  section "Kernel log (current boot)"
  local log clashes parity
  log="$(klog)"
  if [[ -z "$log" ]]; then
    warn "kernel log not readable (run with sudo or join group adm)"
  else
    local pad; pad="$(grep -E 'sdw_pad_drive:' <<<"$log" | tail -n1 || true)"
    if [[ "$pad" == *"8 mA: 0"* ]]; then ok "pad drive: ${pad##*] }"
    elif [[ -n "$pad" ]]; then bad "pad drive: ${pad##*] }"; rc=1
    else bad "no sdw_pad_drive message this boot"; rc=1; fi
    grep -E 'registered SoundWire machine|no card from this controller' <<<"$log" | tail -n2 | sed 's/^/  kernel: /' || true
    clashes="$(grep -c 'bus clash' <<<"$log" || true)"
    parity="$(grep -ci 'parity' <<<"$log" || true)"
    if ((clashes > 50)); then bad "bus clash messages this boot: $clashes (parity: $parity)"; rc=1
    elif ((clashes > 0)); then warn "bus clash messages this boot: $clashes (parity: $parity); a few at power transitions are normal"
    else ok "no bus clash messages this boot (parity: $parity)"; fi
  fi

  section "SoundWire peripherals"
  local d any=0
  for d in /sys/bus/soundwire/devices/sdw:*; do
    [[ -e "$d" ]] || continue
    any=1
    local s n drv=""
    n="${d##*/}"; s="$(cat "$d/status" 2>/dev/null || echo '?')"
    [[ -L "$d/driver" ]] && drv="$(basename "$(readlink "$d/driver")")"
    case "$n" in *:0718:*) n="$n (RT718, no Linux driver: UNATTACHED is OK)";; esac
    if [[ "$s" == ATTACHED* || "$s" == ALERT* || "$s" == Attached* ]]; then ok "$n: $s ${drv:+[$drv]}"
    elif [[ "$n" == *RT718* ]]; then info "$n: $s"
    else bad "$n: $s ${drv:+[$drv]}"; rc=1; fi
  done
  ((any)) || { bad "no SoundWire peripherals in /sys/bus/soundwire/devices"; rc=1; }

  section "ALSA cards"
  sed 's/^/  /' /proc/asound/cards 2>/dev/null || true
  local idx
  idx="$(mt_card_index)"
  if [[ -n "$idx" ]]; then
    ok "MT8901 card is card $idx (id $(cat "/proc/asound/card$idx/id" 2>/dev/null || echo ?))"
    local drvname longname
    drvname="$(awk -v i="$idx" '$1==i { sub(/.*\]: /, ""); sub(/ - .*/, ""); print; exit }' /proc/asound/cards)"
    longname="$(awk -v i="$idx" 'f { sub(/^ +/, ""); print; exit } $1==i { f=1 }' /proc/asound/cards)"
    say "  driver: $drvname   long name: $longname"
    [[ "$drvname" == mt8901-soundwir ]] && ok "card driver name matches UCM dir conf.d/mt8901-soundwir/" \
      || warn "card driver name '$drvname' does not match UCM dir 'mt8901-soundwir'"
    [[ "$longname.conf" == "$UCM_MAIN" ]] && ok "long name matches $UCM_MAIN" \
      || warn "long name '$longname' does not match $UCM_MAIN: UCM will not select the Surface profile"
    if have alsaucm; then
      local verbs
      if verbs="$(alsaucm -c "hw:$idx" list _verbs 2>&1)"; then
        ok "UCM loads for hw:$idx:"; sed 's/^/      /' <<<"$verbs"
      else
        bad "alsaucm cannot open UCM for hw:$idx: $verbs"; rc=1
      fi
    fi
  else
    bad "no MT8901 card (only: $(awk '/^ *[0-9]+ \[/ { print $2 }' /proc/asound/cards 2>/dev/null | tr -d '[' | xargs))"; rc=1
  fi

  section "Installed files"
  local f
  for f in "$MODPROBE_CONF:n1x-audio-sdw-pads.conf" "$UCM_DIR/$UCM_MAIN:$UCM_MAIN" \
           "$UCM_DIR/$UCM_HIFI:$UCM_HIFI" "$SETTLE_BIN:n1x-sdw-settle" "$SETTLE_UNIT:n1x-sdw-settle.service"; do
    local dst="${f%%:*}" src="$UP/${f##*:}"
    if [[ ! -e "$dst" ]]; then bad "missing $dst"; rc=1
    elif [[ -r "$src" ]] && ! cmp -s "$src" "$dst"; then warn "$dst differs from $src (overwritten by an update?)"
    else ok "$dst"; fi
  done
  systemctl is-enabled --quiet n1x-sdw-settle.service 2>/dev/null && ok "n1x-sdw-settle.service enabled ($(systemctl show -p Result --value n1x-sdw-settle.service 2>/dev/null))" \
    || { bad "n1x-sdw-settle.service not enabled"; rc=1; }
  if grep -q 'FU21 Playback Volume' "$UCM_DIR/$UCM_HIFI" 2>/dev/null; then
    grep -E "rt1320-[12] FU21 Playback Volume" "$UCM_DIR/$UCM_HIFI" | sed 's/^[[:space:]]*/  speaker cap: /'
  fi

  section "PipeWire (user $(invoking_user || true))"
  if have wpctl && out="$(as_user wpctl status 2>/dev/null)"; then
    awk '/^Audio/ { a=1 } /^Video/ { a=0 } a && /Sinks:|Sources:/ { s=1; print "  " $0; next }
         a && s && /(Filters|Streams|Devices):/ { s=0 } a && s && NF > 1 { print "  " $0 }' <<<"$out"
  else
    info "wpctl not available for the user session"
  fi

  section "Result"
  if ((rc == 0)); then ok "internal audio looks healthy"
  else say "  Some checks failed. If you just installed: reboot and run --status again."; fi
  say "  Reminder: keep the -9 dB RT1320 speaker gain cap in the UCM profile (no speaker protection on Linux)."
  return "$rc"
}

case "$MODE" in
  install)   do_install ;;
  uninstall) do_uninstall ;;
  status)    do_status ;;
  stage)     stage_tree "$STAGE_DIR/$PKG-$PKGVER"; echo "staged $STAGE_DIR/$PKG-$PKGVER" ;;
esac
