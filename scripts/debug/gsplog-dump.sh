#!/bin/bash
# Read-only snapshot of the GSP firmware log buffers (LOGINIT/LOGINTR/LOGRM/...) from kernel RAM.
# Usage: sudo bash gsplog-dump.sh TAG   -> /var/log/gsplog-TAG.txt (hex words, nonzero lines only)
# First call of a boot scans all RAM (~10 s) for the buffers and caches the window in /run/gsplog-base.
# Record format (libos v3): args..., header 0x0L NN 0000 OOOOOOOO (NN = words in record, O = offset of the
# log metadata in the 0x20000000 logging section), timestamp(ns). Word 0 of a buffer = put counter.
K=<repo>/fix/src/logfind/logfind-signed.ko
TAG=${1:-now}; OUT=/var/log/gsplog-$TAG.txt
mark="gsplog-mark $TAG $$ $(date +%s%N)"
if [[ ! -s /run/gsplog-base ]]; then
  echo "$mark scan" >/dev/kmsg
  grep -i 'system ram' /proc/iomem | while read r _; do s=0x${r%-*}; e=0x${r#*-}
    insmod $K start=$s size=$((e - s + 1)) minhits=60 2>/dev/null; done
  # lowest page with many headers and a small put counter in word 0 = LOGINIT (first buffer)
  base=$(dmesg | sed -n "/$mark scan/,\$p" | sed -n 's/.*logfind: page pa=\(0x[0-9a-f]*\) hits=\([0-9]*\) w0=\(0x[0-9a-f]*\)$/\1 \2 \3/p' |
         awk '{ if (strtonum($3) > 0 && strtonum($3) < 0x2000 && (pa == "" || strtonum($1) < strtonum(pa))) pa = $1 } END { print pa }')
  [[ -n $base ]] || { echo "gsplog-dump: LOGINIT not found" >&2; exit 1; }
  printf '0x%x\n' $(( (base & ~0xffff) - 0x40000 )) >/run/gsplog-base
fi
base=$(cat /run/gsplog-base)
echo "$mark dump" >/dev/kmsg
insmod $K start=$base size=0x300000 minhits=0 maxpages=800 2>/dev/null
dmesg | sed -n "/$mark dump/,\$p" | grep 'logfind:' | sed 's/^\[[ 0-9.]*\] logfind: //' >"$OUT"
sync -f "$OUT" 2>/dev/null
echo "gsplog-dump: $OUT base=$base lines=$(wc -l <"$OUT")"
