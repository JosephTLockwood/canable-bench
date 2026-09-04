#!/bin/bash
# Runs INSIDE the guest over ssh. Measures raw emulation speed and JVM startup.
echo "== host: $(hostname) $(uname -r) nproc=$(nproc)"
echo "== cpu flags (subset): $(grep -o -wE 'avx|avx2|sse4_2|bmi2|popcnt' /proc/cpuinfo | sort -u | tr '\n' ' ')"
echo "== python loop (3M iterations):"
python3 -c 'import time;t=time.time();sum(i*i for i in range(3000000));print("  %.2f s" % (time.time()-t))'
echo "== java -version wall time:"
/usr/bin/time -f "  %e s wall, %U user" java -version 2>&1 | tail -3
echo "== java -version (second run, warm cache):"
/usr/bin/time -f "  %e s wall, %U user" java -version 2>&1 | tail -1
echo "== simple java compute (1e8 loop, source-file mode = compile + run):"
cat > /tmp/Loop.java <<'EOF'
public class Loop { public static void main(String[] a){ long t=System.nanoTime(); long s=0; for(int i=0;i<100_000_000;i++){ s+=i*(long)i; } System.out.printf("  loop %.2f s (s=%d)%n",(System.nanoTime()-t)/1e9,s); } }
EOF
/usr/bin/time -f "  %e s wall total" java /tmp/Loop.java 2>&1 | tail -2
echo "== tty devices:"; ls -la /dev/hvc* /dev/ttyS0 2>/dev/null
echo "== CAN modules:"; lsmod | grep -E '^(can|slcan|vcan|can_raw)' | awk '{print "  "$1}'
