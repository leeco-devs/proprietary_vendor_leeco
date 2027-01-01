#!/system/bin/sh
# Sample the boot into /cache. boot_probe.txt is a fast timeline (~250 ms)
# that never waits on the slow stack walk: uptime, msm_subsys state,
# /proc/interrupts, watchdog lines, the last 40 dmesg lines, loadavg and the
# process count. The slow loop walks D/R task stacks, ps and the logcat tail
# into boot_probe_detail.txt every ~2 s. The static boot state (cmdline, gpu
# model, clk_summary, first interrupts/subsys/watchdog, wdog stacks) goes into
# boot_clocks.txt once at start. Every sample is synced: a wedge loses
# whatever is still in page cache.
D=/cache
F=$D/boot_probe.txt
S=$D/boot_probe_detail.txt
C=$D/boot_clocks.txt
rm -f $F $S $C
sync

# init.qcom.sh drops console_loglevel to 6 at ~17 s, which is why every capture
# so far looks like the kernel stopped there. Put it back to 8 first.
echo 8 > /proc/sys/kernel/printk

fast() {
	{
		read up idle < /proc/uptime
		echo "===== fast $1 uptime=$up idle=$idle"
		echo "-- msm_subsys state"
		for d in /sys/bus/msm_subsys/devices/*/; do
			name=
			state=
			read name < "${d}name" 2>/dev/null
			read state < "${d}state" 2>/dev/null
			echo "$name $state"
		done
		# The whole file, not a grep: the SLIMbus BAM's IRQ is a plain
		# request_irq whose handler returns IRQ_HANDLED unconditionally, so a
		# level-high storm there pins a CPU without ever showing up as a
		# thread in /proc/*/stack. The interrupt counts are the only cheap
		# evidence for that case.
		echo "-- interrupts"
		cat /proc/interrupts 2>&1
		# One dmesg read feeds both the watchdog grep and the tail: a second
		# full ring read four times a second is avoidable load on a booting
		# phone.
		dmesg 2>/dev/null | awk '
			{ ring[NR % 40] = $0; last = NR
			  if (tolower($0) ~ /msm_watchdog|scm_hb|watchdog/) w[++wn] = $0 }
			END {
			  print "-- watchdog pet state"
			  s = wn - 19; if (s < 1) s = 1
			  for (i = s; i <= wn; i++) print w[i]
			  print "-- dmesg tail (last 40)"
			  s = last - 39; if (s < 1) s = 1
			  for (i = s; i <= last; i++) print ring[i % 40]
			}'
		read la1 la2 la3 runtotal lastpid < /proc/loadavg
		set -- /proc/[0-9]*
		echo "-- loadavg / processes"
		echo "loadavg: $la1 $la2 $la3 $runtotal $lastpid"
		echo "procs: $# running=${runtotal%%/*} total-tasks=${runtotal#*/}"
	} >> $F 2>&1
	sync
}

fast_loop() {
	i=0
	while :; do
		i=$((i + 1))
		fast $i
		if [ "$(getprop sys.boot_completed)" = "1" ]; then
			echo "===== boot completed, fast probe stopping" >> $F
			sync
			exit 0
		fi
		# Bound /cache: at ~250 ms through 60 s and 1 s after, the whole
		# window stays well under 12 MB; this is only a backstop.
		if [ $((i % 16)) -eq 0 ]; then
			sz=$(wc -c < $F 2>/dev/null)
			if [ "${sz:-0}" -gt 25165824 ] 2>/dev/null; then
				echo "===== fast file cap reached, fast loop stopping" >> $F
				sync
				exit 0
			fi
		fi
		read up idle < /proc/uptime
		up=${up%%.*}
		# 250 ms through the 0-60 s window where the old ~22.5 s stop sat, then
		# 1 s so a boot that merely takes a while does not fill /cache.
		if [ "${up:-0}" -lt 60 ] 2>/dev/null; then
			sleep 0.2
		else
			sleep 1
		fi
	done
}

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
	echo "-- interrupts" >> $C
	cat /proc/interrupts >> $C 2>&1
	sync
	echo "-- watchdog pet state" >> $C
	dmesg | grep -iE 'msm_watchdog|scm_hb|Watchdog' | tail -20 >> $C 2>&1
	sync
	# One ps, not a walk of /proc: the previous version forked a cat per pid and
	# then blocked forever on a stack read, which is why the last capture has a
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
	echo "$1" >> $S
	sync
}

stacks() {
	# Same shape as the watchdog loop: one ps, then a bounded read per D/R task.
	# A D task is exactly what we want to see, so the filter stays - but a stack
	# read on one can block indefinitely, so it gets a hard 1 s cap and wchan
	# goes down first in case the cap fires.
	ps -A -o PID,STAT,NAME 2>/dev/null | awk '$2 ~ /^[DR]/ {print $1, $2, $3}' | while read pid st name; do
		echo "== $pid $name $st wchan=$(cat /proc/$pid/wchan 2>/dev/null)" >> $S
		timeout -s KILL 1 cat /proc/$pid/stack >> $S 2>&1
	done
	sync
}

sample() {
	read up idle < /proc/uptime
	say "===== sample $1 uptime=$up"
	stacks
	ps -A -o PID,PPID,STAT,NAME >> $S 2>&1
	sync
	dmesg | grep -iE 'subsys|adsp|err_ready|POWERUP' | tail -100 >> $S 2>&1
	sync
	logcat -d -b all -t 80 >> $S 2>&1
	sync
}

cleanup() {
	kill $fast_pid 2>/dev/null
	sync
}

trap cleanup EXIT
trap 'exit 0' INT TERM HUP

# The slow stack walk can take seconds, so it must not run in the same process
# as the fast loop: start the fast loop first, then do the static snapshot.
fast_loop &
fast_pid=$!

clocks
subsys

n=0
sample first
# 120 samples at ~2 s is about 4 minutes: the fast window catches a stop at
# ~22.5 s, and the slow tail is so a boot that merely takes 45 s is not
# mistaken for a hang and rebooted to recovery.
while [ $n -lt 120 ]; do
	n=$((n + 1))
	sleep 2
	if [ "$(getprop sys.boot_completed)" = "1" ]; then
		say "===== boot completed, probe stopping"
		sync
		exit 0
	fi
	sample $n
done
kill $fast_pid 2>/dev/null
sync
reboot recovery
