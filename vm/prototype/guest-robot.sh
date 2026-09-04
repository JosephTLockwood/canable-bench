#!/bin/bash
# Runs INSIDE the guest. Brings up the bus (vcan or slcan on /dev/hvc0) and runs
# the real robot jar with the hardware natives for a bounded time, sampling load.
#   guest-robot.sh vcan|slcan [seconds]
MODE="${1:-vcan}"; SECS="${2:-75}"; BUS=canivore
sudo modprobe can; sudo modprobe can_raw; sudo modprobe vcan; sudo modprobe slcan
sudo pkill slcand 2>/dev/null; sleep 0.5
sudo ip link del "$BUS" 2>/dev/null
if [ "$MODE" = slcan ]; then
  ls -la /dev/hvc0
  sudo slcand -o -c -s8 /dev/hvc0 "$BUS" || { echo "slcand FAILED"; exit 1; }
  sleep 0.5
  sudo ip link set up "$BUS" || { echo "link up FAILED"; exit 1; }
else
  sudo ip link add dev "$BUS" type vcan && sudo ip link set up "$BUS"
fi
echo "== link:"; ip -d link show "$BUS" | sed 's/^/   /' | head -3
echo "== 5 s of bus traffic before the robot (hardware present?):"
timeout 5 candump -n 15 "$BUS" | sed 's/^/   /'
echo "   frames seen in 5 s: $(timeout 5 candump "$BUS" 2>/dev/null | wc -l)"
echo "== robot run ($SECS s, NOGUI)"
cd /opt/bench || exit 1
T0=$(date +%s.%N)
BENCH_RUN_SECONDS=$SECS NOGUI=1 BENCH_CWD=/opt/bench/run ./run-robot.sh > /tmp/robot.log 2>&1 &
RP=$!
for i in $(seq 1 $((SECS/10 + 2))); do
  sleep 10
  kill -0 $RP 2>/dev/null || break
  printf '   t+%3ds load=%s  log=%s lines  java_cpu=%s%%\n' "$((i*10))" "$(cut -d' ' -f1 /proc/loadavg)" "$(wc -l < /tmp/robot.log)" "$(top -bn1 | awk '/java/ {s+=$9} END {printf "%d", s}')"
done
wait $RP; RC=$?
T1=$(date +%s.%N)
echo "== run-robot.sh exit $RC after $(echo "$T1 - $T0" | bc) s"
echo "== key log lines:"
grep -aE 'robot launch at|Robot program start|CANbus Connected|hardware natives|JNI ABI|Loop time|overrun|Watchdog|Could not transmit|FAIL|Exception|Error' /tmp/robot.log | head -40 | sed 's/^/   /'
echo "== first 'Robot program starting' relative to java launch:"
grep -an 'robot launch at\|Robot program start' /tmp/robot.log | head -3 | sed 's/^/   /'
echo "== bus counters:"; ip -s link show "$BUS" | sed 's/^/   /'
echo "== full log length: $(wc -l < /tmp/robot.log) lines"
