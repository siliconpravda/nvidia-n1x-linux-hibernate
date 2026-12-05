#!/bin/bash
# Set up the persistent raw-disk kernel log (src/hibdbg): log file, module, modprobe options, initramfs.
# Re-run after a kernel update. Safe to re-run (keeps the file if its mapping is unchanged).
set -euo pipefail
KV=${KV:-7.0.14-1025-nvidia-hib}
IMG=/hibdbg.img
SLOTS=8
SIZE_MB=256
SRC=<repo>/fix/src/hibdbg
[ "$(id -u)" = 0 ] || { echo "run as root"; exit 1; }
make -C /lib/modules/$KV/build M=$SRC modules >/dev/null
if [ ! -f $IMG ]; then
  dd if=/dev/zero of=$IMG bs=1M count=$SIZE_MB conv=fsync status=none
  # slot headers: magic + slot index + epoch 0, at the start of every slot
  python3 -I - "$IMG" $SLOTS <<'PY'
import os, struct, sys
p, n = sys.argv[1], int(sys.argv[2])
blocks = os.path.getsize(p) // 4096
per = blocks // n
with open(p, 'r+b') as f:
    for s in range(n):
        f.seek(s * per * 4096)
        f.write(b'HIBDBG01' + struct.pack('<II', 1, s) + b'\0' * (4096 - 16))
    f.flush(); os.fsync(f.fileno())
PY
  chattr +i $IMG
fi
MM=$(stat -c "%Hd:%Ld" $IMG)
# extents in 4K fs blocks (ext4 block size 4096)
[ "$(stat -f -c %S $IMG)" = 4096 ] || { echo "fs block size not 4096"; exit 1; }
EXT=$(filefrag -v -b4096 $IMG | awk '/^ *[0-9]+:/{gsub(/\.\./," "); gsub(/:/," "); print $4":"$6}' | paste -sd, -)
[ -n "$EXT" ] || { echo "no extents"; exit 1; }
if filefrag -v -b4096 $IMG | grep -qE "unwritten|unknown|delalloc"; then echo "bad extent flags"; exit 1; fi
echo "options hibdbg dev=$MM slots=$SLOTS extents=$EXT" > /etc/modprobe.d/hibdbg.conf
install -D -m644 $SRC/hibdbg.ko /lib/modules/$KV/updates/hibdbg.ko
depmod $KV
echo 'force_drivers+=" hibdbg "   # persistent raw-disk kernel log (fix/src/hibdbg)' > /etc/dracut.conf.d/52-hibdbg.conf
echo 'install_items+=" /etc/modprobe.d/hibdbg.conf "' >> /etc/dracut.conf.d/52-hibdbg.conf
cat /etc/modprobe.d/hibdbg.conf
