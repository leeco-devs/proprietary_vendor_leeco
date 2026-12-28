#!/system/bin/sh
# Sample the boot into /cache. The clock, interrupt and watchdog state go first,
# in their own file, and the per-sample detail follows. Each block is synced.
D=/cache
P=$D/boot_probe.txt
C=$D/boot_clocks.txt
rm -f $P $C
sync

# init.qcom.sh drops console_loglevel to 6 at ~17 s on userdebug, which makes a
# capture look like the kernel stopped there. Put it back to 8 first.
echo 8 > /proc/sys/kernel/printk

subsys() {
	echo "-- msm_subsys state" >> $C
	for d in /sys/bus/msm_subsys/devices/*/; do
		echo "$(cat $d/name 2>/dev/null) $(cat $d/state 2>/dev/null)" >> $C
	done
	sync
}

clocks() {
	echo "===== uptime=$(cut -d' ' -f1 /proc/uptime)" >> $C
	echo "-- cmdline" >> $C
	cat /proc/cmdline >> $C 2>&1
	cat /sys/class/kgsl/kgsl-3d0/gpu_model >> $C 2>&1
	cat /sys/kernel/debug/clk/clk_summary 2>/dev/null | grep -iE 'ipa|mdp|mdss|dsi' >> $C 2>&1
	sync
	# The whole file, not a grep: the SLIMbus BAM's IRQ is a plain request_irq
	# whose handler returns IRQ_HANDLED unconditionally, so a level-high storm
	# there pins a CPU without ever showing up as a thread in /proc/*/stack.
	# The interrupt counts are the only cheap evidence for that case.
	echo "-- interrupts" >> $C
	cat /proc/interrupts >> $C 2>&1
	sync
	echo "-- watchdog pet state" >> $C
	dmesg | grep -iE 'msm_watchdog|scm_hb|Watchdog' | tail -20 >> $C 2>&1
	sync
	# One ps, not a walk of /proc: an earlier version forked a cat per pid and
	# then blocked forever on a stack read, which is why one capture had a
	# clocks file and no probe file at all. Every stack read is bounded, and
	# wchan is written first because it is cheap and never blocks.
	wd=$(ps -A -o PID,STAT,NAME 2>/dev/null | grep -iE 'wdog|atchdog')
	echo "$wd" >> $C
	echo "$wd" | while read pid st name; do
		echo "== $pid $name $st wchan=$(cat /proc/$pid/wchan 2>/dev/null)" >> $C
		timeout -s KILL 1 cat /proc/$pid/stack >> $C 2>&1
	done
	sync
}

say() {
	echo "$1" >> $P
	sync
}

stacks() {
	# Same shape as the watchdog loop: one ps, then a bounded read per D/R task.
	# A D task is exactly what we want to see, so the filter stays - but a stack
	# read on one can block indefinitely, so it gets a hard 1 s cap and wchan
	# goes down first in case the cap fires.
	ps -A -o PID,STAT,NAME 2>/dev/null | awk '$2 ~ /^[DR]/ {print $1, $2, $3}' | while read pid st name; do
		echo "== $pid $name $st wchan=$(cat /proc/$pid/wchan 2>/dev/null)" >> $P
		timeout -s KILL 1 cat /proc/$pid/stack >> $P 2>&1
		sync
	done
}

sample() {
	say "===== sample $1 uptime=$(cut -d' ' -f1 /proc/uptime)"
	clocks
	subsys
	stacks
	ps -A -o PID,PPID,STAT,NAME >> $P 2>&1
	sync
	dmesg | grep -iE 'subsys|adsp|err_ready|POWERUP' | tail -100 >> $P 2>&1
	sync
	logcat -d -b all -t 80 >> $P 2>&1
	sync
}

clocks
n=0
sample first
# 300 samples at ~2 s is about 10 minutes: zl1's first boot after a fresh build
# can take several minutes, so allow that before rebooting to recovery.
while [ $n -lt 300 ]; do
	n=$((n + 1))
	# 2 s cadence until 14 s, 500 ms through the 14-30 s window where a stop is
	# most likely, then 2 s again. The fast window is what catches a storm that
	# starts around 16.9 s; the slow tail is so a boot that merely takes a while
	# is not mistaken for a hang and rebooted to recovery.
	sec=$(cut -d' ' -f1 /proc/uptime)
	sec=${sec%%.*}
	if [ "${sec:-0}" -ge 14 ] && [ "${sec:-0}" -lt 30 ] 2>/dev/null; then
		sleep 0.5
	else
		sleep 2
	fi
	if [ "$(getprop sys.boot_completed)" = "1" ]; then
		say "===== boot completed, probe stopping"
		sync
		exit 0
	fi
	sample $n
done
sync
reboot recovery
