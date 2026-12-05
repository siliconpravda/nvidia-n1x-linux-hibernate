#!/bin/bash
# Launched by ~/.config/autostart/surface-autoloop.desktop on every GNOME login.
# Stop the loop: rm <repo>/fix/autoloop/ENABLED
D=<repo>/fix/autoloop
cd <repo>/fix || exit 1
[[ -e $D/ENABLED ]] || exit 0
# 2026-12-04 iter43: user asked for NO screen lock after reboots while debugging (old lock line in start.sh.bak-iter43).
MAX=120
n=$(( $(cat $D/state 2>/dev/null || echo 0) + 1 ))
if (( n > MAX )); then echo "autoloop: iteration $n > $MAX, not starting. Edit $D/state to continue."; rm -f $D/ENABLED; exec bash; fi
echo $n > $D/state
echo "$(date '+%F %T') autoloop iteration $n" >> $D/runs.log
sleep 20   # let the desktop, network and drivers settle
exec systemd-inhibit --what=idle --who=surface-autoloop --why="hibernate test loop running" --mode=block $HOME/.local/bin/claude --dangerously-skip-permissions "$(cat $D/prompt.txt) (iteration $n of max $MAX)"
