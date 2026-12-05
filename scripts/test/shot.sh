#!/bin/bash
# Take a full-screen screenshot of the running GNOME session through the desktop portal
# (no dialog: permission store has screenshot=yes) and move it to $1. Run as the desktop user.
out=${1:?usage: shot.sh OUT.png}
export XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
export DBUS_SESSION_BUS_ADDRESS=${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}
m=$(mktemp); tok=s$$
timeout 25 gdbus monitor --session --dest org.freedesktop.portal.Desktop --object-path /org/freedesktop/portal/desktop/request/$(busctl --user status 2>/dev/null | awk -F= '/^UniqueName/{gsub(/[:]/,"",$2); gsub(/\./,"_",$2); print $2}')/$tok >$m 2>&1 &
mp=$!
before=$(ls -t ~/Pictures/Screenshot*.png 2>/dev/null | head -1)
gdbus call --session --dest org.freedesktop.portal.Desktop --object-path /org/freedesktop/portal/desktop --method org.freedesktop.portal.Screenshot.Screenshot "" "{'interactive': <false>, 'handle_token': <'$tok'>}" >/dev/null || { kill $mp; echo "shot: portal call failed" >&2; exit 1; }
for i in $(seq 40); do
  new=$(ls -t ~/Pictures/Screenshot*.png 2>/dev/null | head -1)
  if [ -n "$new" ] && [ "$new" != "$before" ]; then sleep 0.5; mv "$new" "$out"; kill $mp 2>/dev/null; rm -f $m; echo "shot: $out"; exit 0; fi
  sleep 0.5
done
kill $mp 2>/dev/null; rm -f $m; echo "shot: no file after 20 s" >&2; exit 2
