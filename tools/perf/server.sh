#!/bin/sh
# Server side of the performance baseline, run as root in a Fedora VM:
# setup, storage, znfsd or the kernel's nfsd, cache drops, CPU counters,
# sync tracing, and profiles. See README.md beside this file.
set -eu

EXPORT=/srv/perf
STATE=/var/lib/znfsd-perf
IMG=$STATE/disk.img
CLIENTS=${CLIENTS:-192.168.213.0/24}

usage() {
	echo "usage: server.sh prep | user | storage [GIB] | znfsd BIN | kernel | stop | drop | trim | cpu | syncs SECONDS | profile SECONDS OUT [znfsd|all] | report OUT" >&2
	exit 2
}

[ $# -ge 1 ] || usage
cmd=$1
shift

case $cmd in
prep)
	# terrarium's named network hands out a default route via the VM's own
	# address and a DNS server that doesn't answer, and systemd-resolved
	# can wedge; resolve through 1.1.1.1 over the NAT interface instead.
	route=$(ip route show default | grep 'dev enp0s2' | head -1 || true)
	[ -z "$route" ] || ip route del $route
	sed -i 's/^hosts:.*/hosts: files dns myhostname/' /etc/nsswitch.conf
	rm -f /etc/resolv.conf
	echo nameserver 1.1.1.1 >/etc/resolv.conf
	timeout 600 dnf -y -q install nfs-utils rpcbind perf strace
	;;
user)
	# The tests' user, UID and GID 501, as a macOS VM's first account.
	getent group perf >/dev/null || groupadd -g 501 perf
	id perf >/dev/null 2>&1 || useradd -u 501 -g 501 -M -N -s /sbin/nologin perf
	;;
storage)
	# ext4 on a loop device over a file on the VM's root file system (btrfs,
	# copy-on-write off), with direct I/O so pages aren't cached twice.
	mkdir -p "$STATE" "$EXPORT"
	if ! mountpoint -q "$EXPORT"; then
		rm -f "$IMG"
		touch "$IMG"
		chattr +C "$IMG" 2>/dev/null || true
		truncate -s "${1:-3}G" "$IMG"
		dev=$(losetup --direct-io=on -f --show "$IMG")
		mkfs.ext4 -q "$dev"
		mount "$dev" "$EXPORT"
	fi
	chown 501:501 "$EXPORT"
	df -hT "$EXPORT" | tail -1
	;;
znfsd)
	# znfsd as root, acting as each caller, on its fixed ports, registered
	# with the VM's rpcbind; default squash (root), read-write.
	bin=$1
	systemctl stop nfs-server rpc-statd nfs-mountd 2>/dev/null || true
	exportfs -ua 2>/dev/null || true
	systemctl stop znfsd-perf 2>/dev/null || true
	systemctl reset-failed znfsd-perf 2>/dev/null || true
	systemctl start rpcbind
	rm -f "$STATE"/state "$STATE"/znfsd.conf
	# Installed where SELinux lets systemd run it, as znfsd for pidof.
	install -m 755 "$bin" /usr/local/bin/znfsd
	restorecon /usr/local/bin/znfsd 2>/dev/null || true
	systemd-run --unit=znfsd-perf --collect /usr/local/bin/znfsd --state "$STATE/state" --config "$STATE/znfsd.conf" \
		--socket /run/znfsd-perf.sock serve --web 127.0.0.1:8049 "$EXPORT:rw:$CLIENTS"
	sleep 2
	systemctl is-active znfsd-perf
	pidof znfsd
	;;
kernel)
	# Linux's nfsd on the same storage: sync, root squash, as znfsd's export.
	systemctl stop znfsd-perf 2>/dev/null || true
	nfsconf --set nfsd vers3 y
	echo "$EXPORT $CLIENTS(rw,sync,no_subtree_check,insecure)" >/etc/exports.d/perf.exports
	# 1 MiB transfers, as znfsd offers (the default scales with RAM: 256
	# KiB at 2 GB); settable only while nfsd is stopped.
	systemctl stop nfs-server
	mountpoint -q /proc/fs/nfsd || mount -t nfsd nfsd /proc/fs/nfsd
	echo "${KERNEL_BLOCK:-1048576}" >/proc/fs/nfsd/max_block_size
	systemctl start nfs-server
	exportfs -ra
	# A first start's mountd can exit, not finding etab yet.
	systemctl restart nfs-mountd
	# Fedora 45's nfsdctl can start no threads ("Protocol not supported").
	[ "$(cat /proc/fs/nfsd/threads)" != 0 ] || timeout 20 rpc.nfsd 16 2>/dev/null || true
	exportfs -v
	echo "threads $(cat /proc/fs/nfsd/threads), max_block_size $(cat /proc/fs/nfsd/max_block_size)"
	;;
stop)
	systemctl stop znfsd-perf 2>/dev/null || true
	systemctl stop nfs-server 2>/dev/null || true
	;;
drop)
	sync
	echo 3 >/proc/sys/vm/drop_caches
	;;
trim)
	# Return deleted blocks to the root file system, which the loop file
	# otherwise fills (a 5 GB root holds little else).
	fstrim "$EXPORT"
	;;
cpu)
	# Busy CPU time since boot, all CPUs, in seconds; diff two readings.
	awk -v hz="$(getconf CLK_TCK)" '/^cpu /{printf "%.2f\n", ($2+$3+$4+$7+$8)/hz}' /proc/stat
	;;
syncs)
	# Which files znfsd syncs, and how many directory changes it makes, for
	# SECONDS while a client works.
	secs=$1 out=$STATE/syncs.txt
	timeout -s INT "$secs" strace -f -y -qq -o "$out" \
		-e trace=fsync,fdatasync,syncfs,sync_file_range,mkdirat,unlinkat,renameat,renameat2,openat -p "$(pidof znfsd)" || true
	echo "syncs: $(grep -cE ' (fsync|fdatasync|syncfs|sync_file_range)\(' "$out")"
	# Synced paths, each marked dir or file as it is now (a removed one
	# counts as a file, so keep what the client made until this ends).
	grep -E ' (fsync|fdatasync|syncfs)\(' "$out" | sed -E 's/.*\(([0-9]+)<([^>]*)>.*/\2/' | sort -u |
		while read -r p; do if [ -d "$p" ]; then echo "dir $p"; else echo "file $p"; fi; done |
		awk '{n[$1]++} END {printf "synced paths: %d dirs, %d files\n", n["dir"], n["file"]}'
	echo "creates $(grep -c O_CREAT "$out"), mkdirs $(grep -c mkdirat "$out"), unlinks $(grep -c unlinkat "$out"), renames $(grep -cE 'renameat2?\(' "$out")"
	;;
profile)
	# Sample znfsd (or every CPU, for the kernel's nfsd) for SECONDS.
	secs=$1 out=$2 what=${3:-znfsd}
	if [ "$what" = znfsd ]; then
		perf record -q -F 499 --call-graph dwarf,16384 -p "$(pidof znfsd)" -o "$out" -- sleep "$secs"
	else
		perf record -q -F 499 -a -g -o "$out" -- sleep "$secs"
	fi
	;;
report)
	# Self time by symbol, then time including callees.
	out=$1
	perf report -i "$out" --stdio --no-children --sort sym --percent-limit 1 2>/dev/null | grep -E '^ +[0-9]' | head -30
	echo ---
	perf report -i "$out" --stdio --children --sort sym --percent-limit 3 -g none 2>/dev/null | grep -E '^ +[0-9]' | head -60
	;;
*)
	usage
	;;
esac
