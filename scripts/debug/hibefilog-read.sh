#!/bin/bash
# Read the HibLogNNN EFI variables written by hibefilog, print them in order.
# Usage: sudo bash hibefilog-read.sh [--delete]   (delete frees the NVRAM space)
G=5b1c0de5-4849-424c-4f47-000000000038
D=/sys/firmware/efi/efivars
shopt -s nullglob
for f in $D/HibLog[0-9][0-9][0-9]-$G; do tail -c +5 "$f"; done
if [[ $1 == --delete ]]; then
  for f in $D/HibLog[0-9][0-9][0-9]-$G; do chattr -i "$f" 2>/dev/null; rm -f "$f"; done
fi
