#!/bin/zsh
# Usage: ./measure.sh <process-name> [seconds]
# Samples memory footprint, CPU %, idle wakeups and Energy Impact (no sudo needed).
set -u
NAME=$1; SECS=${2:-20}
PID=$(pgrep -x "$NAME" | head -1) || { echo "$NAME not running"; exit 1; }
echo "== $NAME (pid $PID), ${SECS}s =="
top -l $((SECS/2 + 1)) -s 2 -pid $PID -stats cpu,mem,idlew,power,threads | awk -v p=$PID '
  $0 ~ /^ *[0-9.]+ +[0-9]+[KMG]/ { if (n++ == 0) next; cpu+=$1; w+=$3; e+=$4; m=$2 }
  END { if (n>1) printf "avg CPU %.2f%%   avg idle wakeups %.0f/s   avg energy impact %.2f   mem(top) %s\n", cpu/(n-1), w/(n-1), e/(n-1), m }'
footprint $PID 2>/dev/null | grep -E '^ *(Footprint|phys_footprint)' | head -2
