#!/usr/bin/env bash
#===============================================================================
#  fix-camera.sh  -  Surface Laptop Ultra (NVIDIA N1X, arm64) front + IR camera
#
#  Installs ikegam/surface-ultra-camera 0.2.4 (bundled in ./src/surface-ultra-camera)
#  on Ubuntu: DKMS modules surface_ccu_boot + surface_ultra_cam, their modprobe
#  configuration (stock ov02c10 blacklisted), the libcamera configuration and
#  OV02C10 tuning file, WirePlumber camera names and LIBCAMERA_SOFTISP_MODE=cpu
#  for the user session. Both cameras then show up in PipeWire as
#  "Surface Front Camera" and "Surface IR Camera".
#
#  WARNING: experimental, reverse-engineered driver that programs the camera
#  hardware directly. Versions up to 0.2.2 could reset the whole SoC (HFRP
#  request overflow after ~62 stream starts, suspend with the camera island
#  powered); 0.2.3/0.2.4 fix both (see src/surface-ultra-camera/docs/quirks.md).
#  A bug can still hang the machine. Use at your own risk.
#
#  FIRMWARE: the CCU firmware nvCCU.img is NVIDIA-signed and not redistributable.
#  It must come from this machine's Windows driver store:
#    C:\Windows\System32\DriverStore\FileRepository\nvccu.inf_arm64_*\nvCCU.img
#  Sources tried, in this order:
#    a) --firmware PATH (a file, a folder containing it, or a mounted Windows
#       root); otherwise an automatic search of: this folder, your home
#       (Downloads/Desktop), mounted USB media (/media, /run/media, /mnt), and
#       unmounted vfat/exfat/ntfs partitions (e.g. the 8G "NEW VOLUME"),
#       which are mounted read-only for a moment.
#    b) BitLocker: the Windows partition is unlocked READ-ONLY with your
#       48-digit recovery key (cryptsetup --type bitlk; installs cryptsetup-bin),
#       nvCCU.img is copied, and the volume is closed again. The key is read
#       from the terminal, never echoed, logged or passed on a command line.
#       Get the key at https://account.microsoft.com/devices/recoverykey
#    Copy from Windows (PowerShell, then reboot into Ubuntu with "Restart"):
#       run  ./fix-camera.sh --powershell  to print the one-liner.
#
#  USAGE
#    sudo ./fix-camera.sh                 install / repair (idempotent)
#    sudo ./fix-camera.sh --firmware F    use this nvCCU.img (file/dir/Windows root)
#    sudo ./fix-camera.sh --bitlocker[=/dev/nvme0n1p3]   go straight to (b)
#         ./fix-camera.sh --status        verification report (works as user)
#         ./fix-camera.sh --dry-run       show what would be done
#         ./fix-camera.sh --powershell    print the Windows copy command
#    sudo ./fix-camera.sh --uninstall [--purge-firmware]
#
#  OPTIONS
#    --no-bitlocker       never try the BitLocker route
#    --refresh-firmware   look for nvCCU.img again even if one is installed
#    --no-apt             do not install Ubuntu packages
#    --no-restart-pipewire  do not restart the user's PipeWire/WirePlumber
#    --force              skip the model check
#    -y, --yes            answer yes to questions (BitLocker still asks for the key)
#    -h, --help
#
#  Files changed are listed by --status; overwritten files are backed up to
#  /var/backups/surface-fix/fix-camera-<timestamp>/ (also holds the run log).
#===============================================================================
set -Eeuo pipefail

PROG=$(basename "$0")
SELF=$(readlink -f "$0")
HERE=$(dirname "$SELF")
SRC="$HERE/src/surface-ultra-camera"
PKG=surface-ultra-camera
VER=$(sed -n 's/^PACKAGE_VERSION="\(.*\)"/\1/p' "$SRC/kernel/dkms.conf" 2>/dev/null || true)
KREL=$(uname -r)
FW_DST=/lib/firmware/nvidia/n1x/nvCCU.img
STATE_DIR=/var/lib/surface-fix/camera
MANIFEST=$STATE_DIR/manifest          # files this script installed
ORIGINALS=$STATE_DIR/originals        # "path<TAB>backup" of foreign files we replaced
PKGLIST=$STATE_DIR/packages           # apt packages this script installed
BACKUP_ROOT=/var/backups/surface-fix
TS=$(date +%Y%m%d-%H%M%S)
BACKUP_DIR=$BACKUP_ROOT/fix-camera-$TS
MAPPER=surface-fix-bitlk
WORK=""

# installed config files: "source (relative to $SRC, or @generated)|destination"
CONF_FILES=(
	"packaging/modprobe.conf|/etc/modprobe.d/$PKG.conf"
	"packaging/modules-load.conf|/etc/modules-load.d/$PKG.conf"
	"libcamera/configuration.yaml|/usr/share/libcamera/configuration.yaml"
	"libcamera/ipa/simple/ov02c10.yaml|/usr/share/libcamera/ipa/simple/ov02c10.yaml"
	"wireplumber/50-surface-ultra-camera.conf|/etc/wireplumber/wireplumber.conf.d/50-surface-ultra-camera.conf"
	"@hide-raw|/etc/wireplumber/wireplumber.conf.d/51-surface-ultra-camera-hide-raw.conf"
	"packaging/environment.conf|/etc/environment.d/50-$PKG.conf"
)
# where upstream packaging/install.sh puts the same things (removed to avoid duplicates)
UPSTREAM_ONLY=(
	/usr/share/wireplumber/wireplumber.conf.d/50-surface-ultra-camera.conf
	/usr/lib/environment.d/50-$PKG.conf
)
APT_PKGS=(dkms libcamera-ipa libcamera-tools libcamera-v4l2 v4l-utils
	gstreamer1.0-libcamera libspa-0.2-libcamera pipewire-v4l2)

MODE=install
OPT_FW=""; OPT_BITLK=auto; OPT_BITLK_DEV=""; OPT_DRY=0; OPT_APT=1; OPT_PW=1
OPT_FORCE=0; OPT_YES=0; OPT_PURGE_FW=0; OPT_REFRESH_FW=0

say()  { printf '%s\n' "$*"; }
info() { printf '== %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf '%s: error: %s\n' "$PROG" "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
has() { grep "$@" >/dev/null; }	# like grep -q, but reads all input (no SIGPIPE under pipefail)
is_root() { [[ $EUID -eq 0 ]]; }
need_root() { is_root || die "this needs root: sudo $SELF ${ORIG_ARGS[*]-}"; }
usage() { awk '/^#={20}/ { n++; next } n == 1 { sub(/^# ?/, ""); print } n >= 2 { exit }' "$SELF"; }
run() { if (( OPT_DRY )); then say "  [dry-run] $*"; else "$@"; fi; }

ORIG_ARGS=("$@")
while (($#)); do
	case $1 in
		--status|--check) MODE=status ;;
		--uninstall|--undo|--remove) MODE=uninstall ;;
		--purge-firmware) OPT_PURGE_FW=1 ;;
		--powershell) MODE=powershell ;;
		--firmware) [[ $# -ge 2 ]] || die "--firmware needs a path"; OPT_FW=$2; shift ;;
		--firmware=*) OPT_FW=${1#*=} ;;
		--bitlocker) OPT_BITLK=yes ;;
		--bitlocker=*) OPT_BITLK=yes; OPT_BITLK_DEV=${1#*=} ;;
		--no-bitlocker) OPT_BITLK=no ;;
		--refresh-firmware) OPT_REFRESH_FW=1 ;;
		--dry-run|-n) OPT_DRY=1 ;;
		--no-apt) OPT_APT=0 ;;
		--no-restart-pipewire) OPT_PW=0 ;;
		--force) OPT_FORCE=1 ;;
		-y|--yes) OPT_YES=1 ;;
		-h|--help) usage; exit 0 ;;
		*) usage >&2; die "unknown option: $1" ;;
	esac
	shift
done
[[ -n $OPT_FW ]] && OPT_FW=$(readlink -f -- "$OPT_FW" 2>/dev/null || printf '%s' "$OPT_FW")

# the desktop user (for PipeWire / cam -l / browser hints)
TARGET_USER=${SUDO_USER:-}
if [[ -z $TARGET_USER || $TARGET_USER == root ]]; then
	TARGET_USER=$(logname 2>/dev/null || true)
	[[ $TARGET_USER == root ]] && TARGET_USER=""
	[[ -z $TARGET_USER ]] && ! is_root && TARGET_USER=$(id -un)
fi
TARGET_UID=""; TARGET_HOME=""
if [[ -n $TARGET_USER ]]; then
	TARGET_UID=$(id -u "$TARGET_USER" 2>/dev/null || true)
	TARGET_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6 || true)
fi

# run a command in the desktop user's session (works as root or as that user)
as_user() {
	[[ -n $TARGET_UID ]] || return 1
	local env=(XDG_RUNTIME_DIR=/run/user/$TARGET_UID DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$TARGET_UID/bus)
	if is_root; then
		runuser -u "$TARGET_USER" -- env "${env[@]}" "$@"
	elif [[ $(id -u) == "$TARGET_UID" ]]; then
		env "${env[@]}" "$@"
	else
		return 1
	fi
}

#------------------------------------------------------------------------------
# cleanup of temporary mounts / BitLocker mapping
#------------------------------------------------------------------------------
TMP_MOUNTS=()
cleanup() {
	local m
	for m in "${TMP_MOUNTS[@]}"; do
		if mountpoint -q "$m" 2>/dev/null; then umount "$m" 2>/dev/null || umount -l "$m" 2>/dev/null || true; fi
		rmdir "$m" 2>/dev/null || true
	done
	TMP_MOUNTS=()
	if [[ -e /dev/mapper/$MAPPER ]] && have cryptsetup; then
		cryptsetup close "$MAPPER" 2>/dev/null || warn "could not close /dev/mapper/$MAPPER; run: sudo cryptsetup close $MAPPER"
	fi
	[[ -n $WORK && -d $WORK ]] && rm -rf -- "$WORK"
	return 0
}
trap cleanup EXIT
trap 'exit 130' INT TERM

TMP_MNT=""
tmp_mount() {	# tmp_mount DEV FSTYPE: mount read-only, sets TMP_MNT
	local dev=$1 fs=$2 mnt o=ro,nosuid,nodev,noexec
	mnt=$(mktemp -d /run/surface-fix-mnt.XXXXXX)
	TMP_MOUNTS+=("$mnt")
	TMP_MNT=$mnt
	case $fs in
		vfat|exfat) mount -t "$fs" -o "$o" "$dev" "$mnt" 2>/dev/null && return 0 ;;
		ntfs|ntfs3|ntfs-3g|"")
			mount -t ntfs3 -o "$o" "$dev" "$mnt" 2>/dev/null && return 0
			mount -t ntfs-3g -o "$o" "$dev" "$mnt" 2>/dev/null && return 0 ;;
		*) mount -o "$o" "$dev" "$mnt" 2>/dev/null && return 0 ;;
	esac
	cleanup_mount "$mnt"
	TMP_MNT=""
	return 1
}

#------------------------------------------------------------------------------
# firmware
#------------------------------------------------------------------------------
# Check the nvCCU.img container the way surface_ccu_boot parses it:
# le32 count, count x {char soc[6]; le32 size}, then 0x20000-byte slots; the
# "mt8991" image must start with the type word 0x000c0300.
fw_validate() {
	local f=$1 size
	[[ -f $f && -r $f ]] || { say "  not a readable file: $f"; return 1; }
	size=$(stat -Lc %s -- "$f")
	if (( size < 65536 || size > 64*1024*1024 )); then
		say "  implausible size ($size bytes): $f"; return 1
	fi
	if have python3; then
		python3 -I - "$f" <<'PY' || return 1
import struct, sys
p = sys.argv[1]
d = open(p, 'rb').read()
def bad(m):
    print("  invalid nvCCU.img (%s): %s" % (m, p)); sys.exit(1)
count = struct.unpack_from('<I', d, 0)[0]
if count == 0 or count > 200 or 4 + count * 10 > len(d): bad("bad header, count=%d" % count)
socs = []
for i in range(count):
    ent = d[4 + i*10: 4 + i*10 + 10]
    soc = ent[:6].split(b'\0')[0].decode('ascii', 'replace')
    socs.append(soc)
    if ent[:6] != b'mt8991': continue
    size = struct.unpack_from('<I', ent, 6)[0]
    off = 4 + count*10 + i*0x20000
    if size < 4 or off + size > len(d): bad("mt8991 image out of bounds")
    t = struct.unpack_from('<I', d, off)[0]
    if t != 0x000c0300: bad("mt8991 image type 0x%x" % t)
    print("  valid nvCCU.img: %d bytes, images: %s, mt8991 image %d bytes" % (len(d), ",".join(socs), size))
    sys.exit(0)
bad("no mt8991 image (has: %s)" % ",".join(socs))
PY
	else
		say "  (python3 missing: size check only) $size bytes"
	fi
	return 0
}

# newest nvccu.inf_arm64_*/nvCCU.img in a Windows root (case-insensitive, UTF-16 .inf aware)
fw_from_windows_root() {
	local root=$1 win repo="" img d inf ver key best="" best_key=""
	win=$(find "$root" -mindepth 1 -maxdepth 1 -type d -iname windows -print -quit 2>/dev/null)
	[[ -n $win ]] || return 1
	repo="$win/System32/DriverStore/FileRepository"
	[[ -d $repo ]] || repo=$(find "$win" -mindepth 3 -maxdepth 3 -type d -ipath '*/system32/driverstore/filerepository' -print -quit 2>/dev/null)
	[[ -n $repo && -d $repo ]] || return 1
	while IFS= read -r -d '' img; do
		d=$(dirname "$img")
		inf=$(find "$d" -maxdepth 1 -iname 'nvccu.inf' -print -quit 2>/dev/null)
		ver=""; [[ -n $inf ]] && ver=$(tr -d '\000\r' <"$inf" | grep -ai '^DriverVer' | head -1 || true)
		key=$(printf '%s' "$ver" | sed -nE 's#.*= *([0-9]{2})/([0-9]{2})/([0-9]{4}).*#\3\1\2#p')
		[[ -n $key ]] || key=$(date -d "@$(stat -c %Y "$img")" +%Y%m%d)
		say "  driver store: $d ${ver:+($ver)}" >&2
		if [[ -z $best_key ]] || (( key > best_key )); then best=$img; best_key=$key; fi
	done < <(find "$repo" -mindepth 2 -maxdepth 2 -ipath '*/nvccu.inf_arm64_*/nvccu.img' -type f -print0 2>/dev/null)
	[[ -n $best ]] || return 1
	printf '%s\n' "$best"
}

FW_FOUND=""; FW_ORIGIN=""
fw_take() {	# fw_take FILE ORIGIN: validate and stage a candidate
	local f=$1 origin=$2
	say "  candidate: $f ($origin)"
	fw_validate "$f" || return 1
	cp -f -- "$f" "$WORK/nvCCU.img"
	FW_FOUND="$WORK/nvCCU.img"; FW_ORIGIN="$origin: $f"
	return 0
}

fw_search_path() {	# fw_search_path PATH ORIGIN [maxdepth]
	local p=$1 origin=$2 depth=${3:-4} f
	[[ -e $p ]] || return 1
	if [[ -f $p ]]; then fw_take "$p" "$origin" && return 0; return 1; fi
	if f=$(fw_from_windows_root "$p"); then fw_take "$f" "$origin, Windows driver store" && return 0; fi
	while IFS= read -r -d '' f; do
		fw_take "$f" "$origin" && return 0
	done < <(find "$p" -maxdepth "$depth" -xdev -type f -iname 'nvccu.img' -print0 2>/dev/null)
	return 1
}

fw_auto_search() {
	local m dev fs label rest mnt
	info "looking for nvCCU.img"
	fw_search_path "$HERE" "script folder" 4 && return 0
	if [[ -n $TARGET_HOME ]]; then
		for m in "$TARGET_HOME/Downloads" "$TARGET_HOME/Desktop" "$TARGET_HOME"; do
			fw_search_path "$m" "home" 2 && return 0
		done
	fi
	for m in /media/*/* /media/* /run/media/*/* /mnt /mnt/*; do
		[[ -d $m ]] && mountpoint -q "$m" 2>/dev/null || continue
		fw_search_path "$m" "mounted $m" 4 && return 0
	done
	# mounted partitions anywhere else (e.g. a udisks mount with an odd path)
	while read -r m; do
		[[ $m == / || $m == /boot* || $m == /snap/* || $m == /proc* || $m == /sys* || $m == /run/user/* ]] && continue
		fw_search_path "$m" "mounted $m" 4 && return 0
	done < <(findmnt -rn -t vfat,exfat,ntfs,ntfs3,fuseblk -o TARGET 2>/dev/null | sed 's/\\x20/ /g')
	if ! is_root; then
		say "  (not root: unmounted partitions not searched)"
		return 1
	fi
	# unmounted vfat/exfat/ntfs partitions: mount read-only for a moment
	while read -r dev fs; do
		case $fs in vfat|exfat|ntfs) ;; *) continue ;; esac
		findmnt -rn -S "$dev" >/dev/null 2>&1 && continue
		label=$(lsblk -no LABEL "$dev" 2>/dev/null | head -1)
		say "  checking $dev ($fs${label:+, \"$label\"}) read-only"
		if tmp_mount "$dev" "$fs"; then
			mnt=$TMP_MNT
			if fw_search_path "$mnt" "$dev${label:+ \"$label\"}" 4; then cleanup_mount "$mnt"; return 0; fi
			cleanup_mount "$mnt"
		else
			say "    could not mount $dev"
		fi
	done < <(lsblk -prno NAME,FSTYPE,TYPE 2>/dev/null | awk '$3=="part" && $2!="" {print $1, $2}')
	return 1
}

cleanup_mount() {
	local m=$1 i
	umount "$m" 2>/dev/null || umount -l "$m" 2>/dev/null || true
	rmdir "$m" 2>/dev/null || true
	for i in "${!TMP_MOUNTS[@]}"; do [[ ${TMP_MOUNTS[$i]} == "$m" ]] && unset 'TMP_MOUNTS[i]'; done
	TMP_MOUNTS=("${TMP_MOUNTS[@]}")
}

powershell_hint() {
	cat <<'EOF'
Copy nvCCU.img from Windows (boot Windows, open PowerShell, paste ONE line):

  $d=(Get-Volume -FileSystemLabel 'NEW VOLUME').DriveLetter; $s=Get-ChildItem C:\Windows\System32\DriverStore\FileRepository\nvccu.inf_arm64_*\nvCCU.img | Sort-Object LastWriteTime -Descending | Select-Object -First 1; Copy-Item $s.FullName "${d}:\nvCCU.img"; Get-FileHash "${d}:\nvCCU.img"; $s.FullName

  - "NEW VOLUME" is the 8G FAT partition (nvme0n1p4); a USB stick works too:
    replace the first part with  $d='E'  (its drive letter).
  - If Get-Volume says access denied, run PowerShell as Administrator.
  - If "NEW VOLUME" has no drive letter in Windows (Copy-Item fails with
    ":\nvCCU.img"), give it one in Disk Management, or use a USB stick.
  - Then use Start > Power > RESTART (not Shut down, Fast Startup) into Ubuntu
    and run:  sudo ./fix-camera.sh     (it finds the file by itself)
EOF
}

dislocker_hint() {
	cat <<EOF
Alternative with dislocker (if cryptsetup cannot open this BitLocker volume):
  sudo apt-get install -y dislocker
  sudo mkdir -p /mnt/bitlk /mnt/win
  sudo dislocker -r -V ${1:-/dev/nvme0n1p3} -p -- /mnt/bitlk     # asks for the recovery key
  sudo mount -o ro,loop /mnt/bitlk/dislocker-file /mnt/win
  sudo $SELF --firmware /mnt/win
  sudo umount /mnt/win; sudo umount /mnt/bitlk
EOF
}

apt_install() {	# apt_install PKG... (only those missing)
	local p missing=()
	for p in "$@"; do
		dpkg-query -W -f='${Status}' "$p" 2>/dev/null | has 'install ok installed' || missing+=("$p")
	done
	((${#missing[@]})) || return 0
	if (( ! OPT_APT )); then warn "missing packages (not installed, --no-apt): ${missing[*]}"; return 1; fi
	info "installing Ubuntu packages: ${missing[*]}"
	(( OPT_DRY )) && { say "  [dry-run] apt-get install -y --no-install-recommends ${missing[*]}"; return 0; }
	if ! DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}"; then
		DEBIAN_FRONTEND=noninteractive apt-get update || true
		DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}" || return 1
	fi
	mkdir -p "$STATE_DIR"
	printf '%s\n' "${missing[@]}" >>"$PKGLIST"
	sort -u -o "$PKGLIST" "$PKGLIST"
}

bitlocker_route() {
	local dev=$OPT_BITLK_DEV ans key digits fmt tries=0 mnt f rc
	if [[ -z $dev ]]; then
		dev=$(lsblk -prno NAME,FSTYPE 2>/dev/null | awk '$2=="BitLocker" {print $1; exit}')
	fi
	[[ -n $dev && -b $dev ]] || { say "  no BitLocker partition found"; return 1; }
	info "BitLocker route: Windows partition $dev (opened READ-ONLY, closed afterwards)"
	(( OPT_DRY )) && { say "  [dry-run] would install cryptsetup-bin, ask for the recovery key, cryptsetup open --type bitlk --readonly $dev"; return 1; }
	is_root || { say "  needs root"; return 1; }
	if [[ $OPT_BITLK != yes ]]; then
		if (( OPT_YES )); then ans=y
		elif [[ -t 0 || -r /dev/tty ]]; then
			read -r -p "Unlock $dev read-only with your BitLocker recovery key to copy nvCCU.img? [y/N] " ans </dev/tty || ans=n
		else ans=n; fi
		[[ $ans == [yY]* ]] || return 1
	fi
	have cryptsetup || apt_install cryptsetup-bin || { warn "cryptsetup not available"; return 1; }
	say "  BitLocker metadata (no secrets):"
	cryptsetup bitlkDump "$dev" 2>&1 | grep -E 'Version|Cipher|GUID|Protection|Description' | sed 's/^/    /' || true
	say "  The recovery key is the 48-digit number shown at"
	say "    https://account.microsoft.com/devices/recoverykey   (match the Key ID = first 8 hex digits of the GUID above)"
	if [[ -e /dev/mapper/$MAPPER ]]; then cryptsetup close "$MAPPER" 2>/dev/null || true; fi
	while (( tries < 3 )); do
		tries=$((tries + 1))
		key=""
		IFS= read -r -s -p "  BitLocker recovery key (input hidden, empty to skip): " key </dev/tty || key=""
		printf '\n'
		[[ -n $key ]] || { say "  skipped"; return 1; }
		digits=${key//[^0-9]/}
		key=""
		if (( ${#digits} != 48 )); then say "  that is ${#digits} digits, expected 48"; digits=""; continue; fi
		fmt="${digits:0:6}-${digits:6:6}-${digits:12:6}-${digits:18:6}-${digits:24:6}-${digits:30:6}-${digits:36:6}-${digits:42:6}"
		digits=""
		rc=0
		printf '%s' "$fmt" | cryptsetup open --type bitlk --readonly --key-file=- "$dev" "$MAPPER" 2>"$WORK/cs.err" || rc=$?
		fmt=""
		if (( rc == 0 )); then break; fi
		sed 's/^/    cryptsetup: /' "$WORK/cs.err" >&2
		if grep -qiE 'not supported|unsupported' "$WORK/cs.err"; then
			warn "cryptsetup cannot open this BitLocker volume."
			dislocker_hint "$dev"; powershell_hint
			return 1
		fi
		say "  wrong key? (attempt $tries/3)"
	done
	[[ -e /dev/mapper/$MAPPER ]] || { dislocker_hint "$dev"; return 1; }
	if tmp_mount "/dev/mapper/$MAPPER" ntfs; then
		mnt=$TMP_MNT
	else
		warn "unlocked, but could not mount the NTFS volume read-only (Windows hibernated / Fast Startup?)."
		say "  Boot Windows, disable Fast Startup or use Restart, then retry - or use the PowerShell route."
		cryptsetup close "$MAPPER" || true
		return 1
	fi
	rc=1
	if f=$(fw_from_windows_root "$mnt"); then
		fw_take "$f" "BitLocker $dev, Windows driver store" && rc=0
	else
		warn "no nvccu.inf_arm64_*/nvCCU.img in the Windows driver store on $dev"
	fi
	cleanup_mount "$mnt"
	cryptsetup close "$MAPPER" && say "  BitLocker volume closed"
	return $rc
}

ensure_firmware() {
	if [[ -z $OPT_FW && $OPT_REFRESH_FW == 0 && -f $FW_DST ]] && fw_validate "$FW_DST" >/dev/null; then
		say "  firmware already installed: $FW_DST"; fw_validate "$FW_DST"
		return 0
	fi
	if [[ -n $OPT_FW ]]; then
		info "using --firmware $OPT_FW"
		fw_search_path "$OPT_FW" "--firmware" 5 || die "no valid nvCCU.img at $OPT_FW"
	elif [[ $OPT_BITLK == yes ]] || ! fw_auto_search; then
		[[ $OPT_BITLK == yes ]] || say "  nvCCU.img not found on files/partitions that are readable without a key."
		if [[ $OPT_BITLK == no ]] || ! bitlocker_route; then
			say ""
			powershell_hint
			say ""
			say "Or unlock BitLocker here:  sudo $SELF --bitlocker"
			say "Or point at a copy:        sudo $SELF --firmware /path/to/nvCCU.img"
			(( OPT_DRY )) && return 0
			exit 3
		fi
	fi
	say "  using: $FW_ORIGIN"
	if [[ -f $FW_DST ]] && cmp -s "$FW_FOUND" "$FW_DST"; then
		say "  identical to the installed $FW_DST"; return 0
	fi
	backup_file "$FW_DST"
	run install -Dm644 "$FW_FOUND" "$FW_DST"
	(( OPT_DRY )) || say "  installed $FW_DST (sha256 $(sha256sum "$FW_DST" | cut -c1-16)...)"
}

#------------------------------------------------------------------------------
# files
#------------------------------------------------------------------------------
backup_file() {
	local f=$1 b
	[[ -e $f ]] || return 0
	(( OPT_DRY )) && { say "  [dry-run] back up $f" >&2; return 0; }
	b="$BACKUP_DIR/${f#/}"
	mkdir -p "$(dirname "$b")"
	cp -a -- "$f" "$b"
	printf '%s\n' "$b"
}

in_manifest() { [[ -f $MANIFEST ]] && grep -qxF -- "$1" "$MANIFEST"; }

hide_raw_conf() {
	cat <<'EOF'
# surface-fix (fix-camera.sh): turn off WirePlumber's V4L2 camera monitor.
# The raw V4L2 nodes of surface_ultra_cam only carry 10-bit Bayer / grey that
# apps cannot use, and opening them makes the libcamera cameras busy. With
# WirePlumber 0.5.17 even a device.disabled rule on those nodes is not enough:
# the libcamera cameras are then never created in PipeWire (seen 2026-12-03).
# libcamera covers USB (UVC) webcams too, so nothing is lost. The usable
# cameras are "Surface Front Camera" and "Surface IR Camera".
wireplumber.profiles = {
  main = { monitor.v4l2 = disabled }
}
EOF
}

install_conf_files() {
	local entry src dst tmp bak changed=0
	info "configuration files"
	for entry in "${CONF_FILES[@]}"; do
		src=${entry%%|*}; dst=${entry#*|}
		if [[ $src == @hide-raw ]]; then tmp="$WORK/hide-raw.conf"; hide_raw_conf >"$tmp"; src=$tmp
		else src="$SRC/$src"; fi
		[[ -f $src ]] || die "missing $src"
		if [[ -f $dst ]] && cmp -s "$src" "$dst"; then
			say "  ok        $dst"
		else
			if [[ -e $dst ]]; then
				bak=$(backup_file "$dst")
				if (( ! OPT_DRY )) && ! in_manifest "$dst" && [[ -n $bak ]]; then
					printf '%s\t%s\n' "$dst" "$bak" >>"$ORIGINALS"
					say "  (existing $dst was not ours; backed up, restored on --uninstall)"
				fi
			fi
			run install -Dm644 "$src" "$dst"
			(( OPT_DRY )) || say "  installed $dst"; changed=1
		fi
		(( OPT_DRY )) || in_manifest "$dst" || printf '%s\n' "$dst" >>"$MANIFEST"
	done
	for dst in "${UPSTREAM_ONLY[@]}"; do
		if [[ -e $dst ]]; then
			backup_file "$dst" >/dev/null; run rm -f "$dst"; say "  removed duplicate from upstream install.sh: $dst"
		fi
	done
	CONF_CHANGED=$changed
}

remove_sucamd() {	# the 0.1 release
	[[ -e /etc/systemd/system/sucamd.service || -e /usr/local/bin/sucamd ]] || return 0
	info "removing sucamd (0.1 release)"
	run systemctl disable --now sucamd sucamd-ir 2>/dev/null || true
	run rm -f /etc/systemd/system/sucamd.service /etc/systemd/system/sucamd-ir.service /usr/local/bin/sucamd
	run systemctl daemon-reload
}

#------------------------------------------------------------------------------
# DKMS
#------------------------------------------------------------------------------
dkms_versions() { dkms status "$PKG" 2>/dev/null | sed -n "s#^$PKG/\([^,:]*\)[,:].*#\1#p" | sort -u; }

dkms_install() {
	local dst=/usr/src/$PKG-$VER old same=1 f
	info "DKMS $PKG/$VER for $KREL"
	[[ -d /lib/modules/$KREL/build ]] || die "kernel headers missing: /lib/modules/$KREL/build (apt install linux-headers-$KREL)"
	for old in $(dkms_versions); do
		[[ $old == "$VER" ]] && continue
		say "  removing old $PKG/$old"
		run dkms remove "$PKG/$old" --all || true
		run rm -rf "/usr/src/$PKG-$old"
	done
	for f in "$SRC"/kernel/{dkms.conf,Kbuild,*.c,*.h}; do
		cmp -s "$f" "$dst/$(basename "$f")" || { same=0; break; }
	done
	if (( same )) && dkms status -m "$PKG" -v "$VER" -k "$KREL" 2>/dev/null | has ': installed'; then
		say "  already built and installed"
		return 0
	fi
	if (( ! same )); then
		[[ -n $(dkms status -m "$PKG" -v "$VER" 2>/dev/null) ]] && run dkms remove "$PKG/$VER" --all
		run rm -rf "$dst"
		run install -d "$dst"
		run install -m644 "$SRC"/kernel/{dkms.conf,Kbuild,*.c,*.h} "$dst/"
	fi
	[[ -n $(dkms status -m "$PKG" -v "$VER" 2>/dev/null) ]] || run dkms add -m "$PKG" -v "$VER"
	run dkms install -m "$PKG" -v "$VER" -k "$KREL" || die "dkms install failed; see /var/lib/dkms/$PKG/$VER/build/make.log"
	(( OPT_DRY )) || say "  $(modinfo -k "$KREL" -n surface_ultra_cam 2>/dev/null)"
}

initramfs_has_ov02c10() {
	have lsinitramfs && [[ -r /boot/initrd.img-$KREL ]] && lsinitramfs "/boot/initrd.img-$KREL" 2>/dev/null | has '/ov02c10\.ko'
}

#------------------------------------------------------------------------------
# load the drivers now
#------------------------------------------------------------------------------
klog() { journalctl -k -b --no-pager 2>/dev/null || dmesg 2>/dev/null || true; }

mod_stale() {	# loaded module differs from what modprobe would load now?
	local m=$1 a b
	[[ -d /sys/module/$m ]] || return 1
	a=$(cat "/sys/module/$m/srcversion" 2>/dev/null || true)
	b=$(modinfo -k "$KREL" -F srcversion "$m" 2>/dev/null || true)
	[[ -n $a && -n $b && $a != "$b" ]]
}

load_modules() {
	local i
	info "loading the drivers (no reboot needed)"
	(( OPT_DRY )) && { say "  [dry-run] rmmod ov02c10; modprobe surface_ccu_boot surface_ultra_cam"; return 0; }
	if [[ -d /sys/module/ov02c10 ]]; then
		modprobe -r ov02c10 2>/dev/null || rmmod ov02c10 2>/dev/null || warn "could not unload stock ov02c10 (reboot fixes it; it is blacklisted now)"
		say "  unloaded stock ov02c10"
	fi
	if mod_stale surface_ultra_cam; then
		rmmod surface_ultra_cam 2>/dev/null && say "  unloaded old surface_ultra_cam" || { warn "old surface_ultra_cam is in use; reboot to load the new one"; NEED_REBOOT=1; }
	fi
	if mod_stale surface_ccu_boot; then
		warn "an older surface_ccu_boot is loaded; it is not unloaded while running (reboot to switch)"; NEED_REBOOT=1
	fi
	if [[ ! -d /sys/module/surface_ccu_boot ]]; then
		modprobe surface_ccu_boot || warn "modprobe surface_ccu_boot failed"
		for i in $(seq 1 30); do
			klog | has -E 'surface-ccu-boot.*(firmware running|cannot load|fw:|timeout|error|rejected)' && break
			sleep 0.5
		done
	fi
	modprobe surface_ultra_cam || warn "modprobe surface_ultra_cam failed"
	for i in $(seq 1 20); do compgen -G '/dev/media*' >/dev/null && break; sleep 0.5; done
	say "  kernel log:"
	klog | grep -E 'surface-ccu-boot|surface-ultra-cam|surface_ccu_boot|surface_ultra_cam' | tail -n 12 | sed 's/^/    /' || true
}

user_session_refresh() {
	(( OPT_PW )) || { say "  (not restarting PipeWire: log out and back in)"; return 0; }
	[[ -n $TARGET_USER && -S /run/user/$TARGET_UID/bus ]] || { say "  no running desktop session found: log out and back in"; return 0; }
	info "updating $TARGET_USER's session (LIBCAMERA_SOFTISP_MODE=cpu, restart PipeWire/WirePlumber)"
	(( OPT_DRY )) && return 0
	as_user systemctl --user set-environment LIBCAMERA_SOFTISP_MODE=cpu || true
	as_user systemctl --user restart pipewire.service pipewire-pulse.service wireplumber.service 2>/dev/null \
		|| as_user systemctl --user restart wireplumber.service 2>/dev/null || warn "could not restart PipeWire; log out and back in"
	sleep 2
}

#------------------------------------------------------------------------------
# status
#------------------------------------------------------------------------------
libcamera_pkg() { { dpkg-query -W -f='${db:Status-Abbrev} ${Package} ${Version}\n' 'libcamera0*' 2>/dev/null | awk '$1=="ii" {print $2, $3}' | sort -V | tail -1; } || true; }
libcamera_so() { { ls /usr/lib/*/libcamera.so.0.* 2>/dev/null | grep -v 'base' | sort -V | tail -1; } || true; }

status() {
	local so v m f pid uf
	set +e	# a report: keep going whatever fails
	say "=== surface-ultra-camera $VER status (kernel $KREL) ==="
	say "model: $(cat /sys/class/dmi/id/product_name 2>/dev/null)"
	say ""
	say "--- DKMS"
	if have dkms; then v=$(dkms status "$PKG" 2>/dev/null); say "  ${v:-not installed}"; else say "  dkms not available"; fi
	say ""
	say "--- firmware $FW_DST"
	if [[ -f $FW_DST ]]; then fw_validate "$FW_DST" || true; else say "  MISSING"; fi
	say ""
	say "--- modules"
	for m in surface_ccu_boot surface_ultra_cam ov02c10; do
		if [[ -d /sys/module/$m ]]; then say "  $m: loaded$(mod_stale "$m" && echo ' (STALE: reboot)')"; else say "  $m: not loaded"; fi
	done
	say "  surface_ccu_boot go=$(cat /sys/module/surface_ccu_boot/parameters/go 2>/dev/null || echo -)  surface_ultra_cam mdev_name=$(cat /sys/module/surface_ultra_cam/parameters/mdev_name 2>/dev/null || echo -)"
	say "  ROT0 NVDA8600 bound: $([[ -e /sys/bus/platform/drivers/surface-ccu-boot/NVDA8600:00 ]] && echo yes || echo no)"
	say ""
	say "--- kernel log (surface-ccu-boot / surface-ultra-cam)"
	if klog | has -E 'surface-ccu-boot|surface-ultra-cam'; then
		klog | grep -E 'surface-ccu-boot|surface-ultra-cam' | tail -n 15 | sed 's/^/  /'
	else
		say "  (none, or kernel log not readable: use sudo)"
	fi
	say ""
	say "--- devices"
	say "  $(ls /dev/media* /dev/video* 2>/dev/null | tr '\n' ' ')"
	compgen -G '/dev/media*' >/dev/null || say "  no /dev/media* (driver not loaded or CCU not booted)"
	if have media-ctl; then
		for m in /dev/media*; do
			[[ -e $m ]] || continue
			say "  $m: $(media-ctl -d "$m" -p 2>/dev/null | grep -m1 -E '^driver' | sed 's/[[:space:]]\+/ /g')  $(media-ctl -d "$m" -p 2>/dev/null | grep -m1 -E '^model' | sed 's/[[:space:]]\+/ /g')"
		done
	else
		say "  media-ctl missing (apt install v4l-utils)"
	fi
	say ""
	say "--- libcamera"
	so=$(libcamera_so)
	v=$(libcamera_pkg)
	say "  ${v:-libcamera not installed}  ($so)"
	if [[ -n $so ]]; then
		grep -aq 'mtk-seninf' "$so" && grep -aq 'supported_devices' "$so" \
			&& say "  simple pipeline knows mtk-seninf and reads configuration.yaml: yes" \
			|| say "  WARNING: this libcamera lacks mtk-seninf / configuration-file support (need >= 0.7)"
	fi
	for f in /usr/share/libcamera/configuration.yaml /usr/share/libcamera/ipa/simple/ov02c10.yaml; do
		say "  $f: $([[ -f $f ]] && echo present || echo MISSING)"
	done
	for uf in /etc/libcamera/configuration.yaml ${TARGET_HOME:+$TARGET_HOME/.config/libcamera/configuration.yaml}; do
		if [[ -f $uf ]] && ! grep -q mtk-seninf "$uf"; then
			warn "$uf exists and takes precedence over /usr/share/libcamera/configuration.yaml but lacks mtk-seninf"
		fi
	done
	if have cam; then
		say "  cam -l (as ${TARGET_USER:-$(id -un)}):"
		{ as_user timeout 20 cam -l 2>&1 || timeout 20 cam -l 2>&1 || true; } | grep -vE '^\[[0-9:. ]+\].*(INFO|DEBUG)' | sed 's/^/    /' | head -n 12
	else
		say "  cam missing (apt install libcamera-tools)"
	fi
	say ""
	say "--- PipeWire session (${TARGET_USER:-?})"
	say "  user manager env: $(as_user systemctl --user show-environment 2>/dev/null | grep LIBCAMERA_SOFTISP_MODE || echo 'LIBCAMERA_SOFTISP_MODE not set (log out/in)')"
	pid=$(pgrep -u "${TARGET_UID:-$(id -u)}" -x pipewire 2>/dev/null | head -1 || true)
	if [[ -n $pid && -r /proc/$pid/environ ]]; then
		say "  running pipewire: $(tr '\0' '\n' </proc/"$pid"/environ | grep LIBCAMERA_SOFTISP_MODE || echo 'started WITHOUT LIBCAMERA_SOFTISP_MODE=cpu (restart it / log out+in)')"
	fi
	if have wpctl; then
		as_user wpctl status 2>/dev/null | sed -n '/^Video/,/^Settings/p' | sed '$d' | sed 's/^/  /' || say "  wpctl status failed"
	fi
	say ""
	say "--- installed by this script"
	if [[ -f $MANIFEST ]]; then
		while read -r f; do say "  $([[ -e $f ]] && echo '   ' || echo 'MISSING') $f"; done <"$MANIFEST"
	else
		say "  (no manifest: not installed by fix-camera.sh)"
	fi
	[[ -f $PKGLIST ]] && say "  packages: $(tr '\n' ' ' <"$PKGLIST")"
	say ""
	apps_hint
	set -e
	return 0
}

apps_hint() {
	local fx
	cat <<'EOF'
--- using the cameras
  * Pick "Surface Front Camera" (IR: "Surface IR Camera", grey only; not both at once).
  * Google Chrome / Chromium: open chrome://flags/#enable-webrtc-pipewire-camera ,
    set "PipeWire Camera support" to Enabled, relaunch (or start with
    --enable-features=WebRtcPipeWireCamera). Without it Chrome only sees raw V4L2.
  * Firefox: uses PipeWire cameras via the camera portal; check about:config
    media.webrtc.camera.allow-pipewire = true.
EOF
	if have snap && snap list firefox >/dev/null 2>&1; then
		fx=$(snap connections firefox 2>/dev/null | awk '$2=="firefox:camera" {print $3}')
		if [[ $fx == - || -z $fx ]]; then
			say "    Firefox is a snap and its camera plug is NOT connected:  sudo snap connect firefox:camera"
		else
			say "    Firefox snap camera plug: connected ($fx)"
		fi
	fi
	cat <<'EOF'
  * Apps without PipeWire camera support:  pw-v4l2 <app>  (pipewire-v4l2; colour cam)
    or  libcamerify <app>  (libcamera-v4l2; also the IR camera).
  * Test:  cam -l ;  cam -c 1 --capture=10
           gst-launch-1.0 libcamerasrc ! videoconvert ! autovideosink
EOF
}

#------------------------------------------------------------------------------
# preflight / install / uninstall
#------------------------------------------------------------------------------
preflight() {
	local so prod
	[[ -d $SRC/kernel && -n $VER ]] || die "sources not found: $SRC"
	[[ $(uname -m) == aarch64 ]] || die "this is for the arm64 Surface Laptop Ultra (uname -m = $(uname -m))"
	prod=$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)
	if [[ $prod != *"Surface Laptop Ultra"* ]] && (( ! OPT_FORCE )); then
		die "model is '$prod', not a Surface Laptop Ultra (use --force to override)"
	fi
	[[ -e /sys/bus/acpi/devices/NVDA8600:00 ]] || warn "ACPI ROT0 (NVDA8600) not found: the CCU cannot be booted"
	[[ -e /sys/bus/i2c/devices/i2c-OVTI02C1:00 ]] || warn "front sensor i2c-OVTI02C1:00 not found (I2C controller driver missing?)"
	[[ -e /sys/bus/i2c/devices/i2c-SMO55F1:00 ]] || warn "IR sensor i2c-SMO55F1:00 not found"
	if have mokutil && mokutil --sb-state 2>/dev/null | has 'SecureBoot enabled'; then
		warn "Secure Boot is on: the DKMS modules are signed with /var/lib/shim-signed/mok/MOK.der, which must be enrolled (mokutil --import) or they will not load"
	fi
	so=$(libcamera_so)
	if [[ -n $so ]]; then
		if ! grep -aq 'supported_devices' "$so" || ! grep -aq 'mtk-seninf' "$so"; then
			warn "installed libcamera ($so) does not look like >= 0.7 (no configuration-file pipeline support / mtk-seninf); the cameras will not be listed"
		fi
	fi
}

do_install() {
	(( OPT_DRY )) || need_root
	preflight
	WORK=$(mktemp -d "${TMPDIR:-/tmp}/fix-camera.XXXXXX")
	if (( ! OPT_DRY )); then
		mkdir -p "$BACKUP_DIR" "$STATE_DIR"
		exec > >(tee -a "$BACKUP_DIR/fix-camera.log") 2>&1
		say "log: $BACKUP_DIR/fix-camera.log"
	else
		say "DRY RUN: nothing is changed"
	fi
	say "WARNING: experimental reverse-engineered camera driver ($PKG $VER). A driver bug can"
	say "         hang or reset the machine (older versions could; 0.2.3+ fix the known cases)."
	NEED_REBOOT=0; CONF_CHANGED=0

	info "step 1/6: firmware (nvCCU.img)"
	ensure_firmware

	info "step 2/6: Ubuntu packages"
	apt_install "${APT_PKGS[@]}" || warn "some packages could not be installed"
	say "  libcamera: $(libcamera_pkg)"

	info "step 3/6: kernel modules"
	remove_sucamd
	dkms_install

	info "step 4/6: configuration"
	install_conf_files
	if initramfs_has_ov02c10; then
		info "ov02c10 is in the initramfs: rebuilding it so the blacklist applies at boot"
		run update-initramfs -u -k "$KREL"
		(( OPT_DRY )) || touch "$STATE_DIR/initramfs-updated"
	fi

	info "step 5/6: load"
	load_modules

	info "step 6/6: desktop session"
	user_session_refresh

	(( OPT_DRY )) && { say ""; say "DRY RUN finished."; return 0; }
	say ""
	status || true
	say ""
	say "=== SUMMARY ==="
	say "firmware:   $FW_DST"
	say "modules:    DKMS $PKG/$VER (rebuilt automatically for new kernels with headers)"
	say "backups:    $BACKUP_DIR"
	say "check:      $SELF --status"
	say "undo:       sudo $SELF --uninstall   (add --purge-firmware to delete nvCCU.img)"
	if (( NEED_REBOOT )); then
		say "NEXT: reboot (an older driver was still loaded)."
	elif compgen -G '/dev/media*' >/dev/null; then
		say "NEXT: if the camera is not offered in apps yet, log out and back in once (or reboot)."
	else
		say "NEXT: no /dev/media* yet - reboot once, then run: $SELF --status"
	fi
}

do_uninstall() {
	need_root
	local f v line dst bak
	mkdir -p "$BACKUP_DIR"
	exec > >(tee -a "$BACKUP_DIR/fix-camera-uninstall.log") 2>&1
	info "unloading modules"
	rmmod surface_ultra_cam 2>/dev/null || [[ ! -d /sys/module/surface_ultra_cam ]] || warn "surface_ultra_cam busy (close camera apps); removed at reboot"
	rmmod surface_ccu_boot 2>/dev/null || true
	info "removing DKMS modules"
	for v in $(dkms_versions); do
		dkms remove "$PKG/$v" --all || true
		rm -rf "/usr/src/$PKG-$v"
	done
	remove_sucamd
	info "removing configuration files (backups in $BACKUP_DIR)"
	{
		for line in "${CONF_FILES[@]}"; do printf '%s\n' "${line#*|}"; done
		printf '%s\n' "${UPSTREAM_ONLY[@]}"
		if [[ -f $MANIFEST ]]; then cat "$MANIFEST"; fi
	} | sort -u | while read -r f; do
		[[ -e $f ]] || continue
		backup_file "$f" >/dev/null
		rm -f "$f" && say "  removed $f"
	done
	if [[ -f $ORIGINALS ]]; then
		while IFS=$'\t' read -r dst bak; do
			[[ -f $bak ]] && install -Dm644 "$bak" "$dst" && say "  restored original $dst"
		done <"$ORIGINALS"
	fi
	if [[ -f $STATE_DIR/initramfs-updated ]]; then
		info "rebuilding initramfs (blacklist removed)"
		update-initramfs -u -k "$KREL" || true
	fi
	if (( OPT_PURGE_FW )); then
		rm -f "$FW_DST" && say "  removed $FW_DST"
		rmdir /lib/firmware/nvidia/n1x 2>/dev/null || true
	else
		[[ -f $FW_DST ]] && say "  kept firmware $FW_DST (use --purge-firmware to delete it)"
	fi
	if [[ -f $PKGLIST ]]; then
		say "  Ubuntu packages installed by this script were left installed: $(tr '\n' ' ' <"$PKGLIST")"
		say "  (remove with: sudo apt remove $(tr '\n' ' ' <"$PKGLIST"))"
	fi
	rm -rf "$STATE_DIR"
	rmdir /var/lib/surface-fix 2>/dev/null || true
	if [[ -n $TARGET_USER && -S /run/user/$TARGET_UID/bus ]]; then
		as_user systemctl --user unset-environment LIBCAMERA_SOFTISP_MODE 2>/dev/null || true
		as_user systemctl --user restart wireplumber.service 2>/dev/null || true
	fi
	say ""
	say "=== SUMMARY: camera driver removed. Reboot to return to the stock state (stock ov02c10 loads again)."
	say "backups/log: $BACKUP_DIR"
}

case $MODE in
	status) status ;;
	powershell) powershell_hint ;;
	uninstall) do_uninstall ;;
	install) do_install ;;
esac
