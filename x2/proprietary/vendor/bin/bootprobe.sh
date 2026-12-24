#!/system/bin/sh
# Sample the failing boot into /cache. The machine stops about 2.4 s after this
# starts, so the two things that decide the open questions go first, in their
# own file: the IPA clock state, and whether the watchdog pet timer is still
# being serviced. Each block is synced.
D=/cache
P=$D/boot_probe.txt
C=$D/boot_clocks.txt
rm -f $P $C
sync

# init.qcom.sh drops console_loglevel to 6 at ~17 s, which is why every capture
# so far looks like the kernel stopped there. Put it back to 8 first.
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
	ps -A -o PID,STAT,NAME 2>/dev/null | grep -iE 'wdog|atchdog' >> $C 2>&1
	for p in /proc/[0-9]*; do
		n=$(cat $p/comm 2>/dev/null)
		case "$n" in
		*wdog*|*atchdog*)
			echo "== $p $n" >> $C
			cat $p/stack >> $C 2>&1
			;;
		esac
	done
	sync
}

say() {
	echo "$1" >> $P
	sync
}

stacks() {
	for p in /proc/[0-9]*; do
		st=$(awk '/^State:/{print $2}' $p/status 2>/dev/null)
		case "$st" in
		D|R)
			echo "== $p $(cat $p/comm 2>/dev/null) $st" >> $P
			cat $p/stack >> $P 2>&1
			sync
			;;
		esac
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
while [ $n -lt 60 ]; do
	n=$((n + 1))
	# 2 s cadence until 14 s, then 0.5 s: a 2 s cadence can put the last sample
	# up to 2 s before a 17.0 s stop, which misses a storm that starts at 16.9.
	sec=$(cut -d' ' -f1 /proc/uptime)
	sec=${sec%%.*}
	if [ "${sec:-0}" -ge 14 ] 2>/dev/null; then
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
