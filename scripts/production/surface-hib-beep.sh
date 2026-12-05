#!/bin/bash
# Audible hibernate status for surface-hibernate (user asked 2026-12-05: lid may be closed, laptop goes into a bag).
#   surface-hib-beep.sh long     one long beep   = hibernate is starting
#   surface-hib-beep.sh short3   three short beeps = all preparation done, image write + power-off follow
# Remove /etc/surface-hibernate-beep to silence it. Never fails, never blocks more than a few seconds.
[[ -e /etc/surface-hibernate-beep ]] || exit 0
U=$(loginctl list-sessions --no-legend 2>/dev/null | awk '$4=="seat0"{print $3; exit}'); U=${U:-$(id -un 1000 2>/dev/null)}; UIDN=$(id -u "$U")
D=/var/tmp; L=$D/surface-hib-beep-long.wav; S=$D/surface-hib-beep-short.wav
[[ -s $L && -s $S ]] || python3 -I - "$L" "$S" <<'PY'
import sys, wave, math, struct
def mk(path, sec, hz):
    w = wave.open(path, 'wb'); w.setnchannels(2); w.setsampwidth(2); w.setframerate(48000)
    n = int(48000 * sec); fr = bytearray()
    for i in range(n):
        env = min(1.0, i / 400, (n - i) / 400)
        v = int(22000 * env * math.sin(2 * math.pi * hz * i / 48000)); fr += struct.pack('<hh', v, v)
    w.writeframes(bytes(fr)); w.close()
mk(sys.argv[1], 0.9, 880); mk(sys.argv[2], 0.13, 1320)
PY
chmod 644 $L $S 2>/dev/null
play() {
  if [[ $EUID == 0 ]]; then
    timeout 4 runuser -u "$U" -- env XDG_RUNTIME_DIR=/run/user/$UIDN pw-play --volume 1.0 "$1" 2>/dev/null && return 0
    timeout 4 aplay -q -D plughw:mt8901soundwire,0 "$1" 2>/dev/null
  else
    XDG_RUNTIME_DIR=/run/user/$UIDN timeout 4 pw-play --volume 1.0 "$1" 2>/dev/null
  fi
}
# a muted speaker would hide the signal: unmute for the beep, then put the mute back
asuser() { if [[ $EUID == 0 ]]; then timeout 3 runuser -u "$U" -- env XDG_RUNTIME_DIR=/run/user/$UIDN "$@"; else XDG_RUNTIME_DIR=/run/user/$UIDN timeout 3 "$@"; fi; }
MUTED=0; asuser wpctl get-volume @DEFAULT_AUDIO_SINK@ 2>/dev/null | grep -q MUTED && { MUTED=1; asuser wpctl set-mute @DEFAULT_AUDIO_SINK@ 0 2>/dev/null; }
trap '[[ $MUTED == 1 ]] && asuser wpctl set-mute @DEFAULT_AUDIO_SINK@ 1 2>/dev/null' EXIT
case $1 in
  long) play $L ;;
  short3) for i in 1 2 3; do play $S; sleep 0.1; done ;;
esac
true
