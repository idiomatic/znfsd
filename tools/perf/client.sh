#!/bin/sh
# Linux client side of the performance baseline, run as root; workloads run
# as the user perf (UID and GID 501). Each prints "NAME VALUE UNIT" lines.
# See README.md beside this file.
set -eu

M=/mnt/perf
WORK=/var/tmp/znfsd-perf
export HOME=$WORK/home

usage() {
	echo "usage: client.sh prep | user | mount SERVER [OPTIONS] | umount | drop | seqwrite MIB | seqread | untar TAR | gitcommit | gitstatus | find | rm | dirops COUNT | fio RW DEPTH JOBS [SECONDS] | stat COUNT | lookup COUNT" >&2
	exit 2
}

as() { runuser -u perf -- env HOME="$HOME" "$@"; }
now() { date +%s.%N; }
since() { awk -v a="$1" -v b="$(now)" 'BEGIN{printf "%.2f", b-a}'; }

[ $# -ge 1 ] || usage
cmd=$1
shift

case $cmd in
prep)
	# As server.sh prep, then SELinux off at the next boot: Fedora 45's
	# kernel (7.2.11) oopsed in selinux_inode_free_security on drop_caches
	# and in sel_write_enforce on setenforce in these VMs. Reboot after.
	route=$(ip route show default | grep 'dev enp0s2' | head -1 || true)
	[ -z "$route" ] || ip route del $route
	sed -i 's/^hosts:.*/hosts: files dns myhostname/' /etc/nsswitch.conf
	rm -f /etc/resolv.conf
	echo nameserver 1.1.1.1 >/etc/resolv.conf
	timeout 600 dnf -y -q install nfs-utils rpcbind fio python3 git
	grubby --update-kernel=ALL --args=selinux=0
	;;
user)
	getent group perf >/dev/null || groupadd -g 501 perf
	id perf >/dev/null 2>&1 || useradd -u 501 -g 501 -M -N perf
	mkdir -p "$HOME" "$M"
	chown perf:perf "$HOME"
	if command -v git >/dev/null; then
		as git config --global user.name perf
		as git config --global user.email perf@example.com
		as git config --global init.defaultBranch main
	fi
	;;
mount)
	server=$1 opts=${2:-}
	mountpoint -q "$M" && umount "$M"
	mount -t nfs -o "vers=3,proto=tcp${opts:+,$opts}" "$server:/srv/perf" "$M"
	nfsstat -m | grep -A1 "^$M " | tail -1 | sed 's/^ *Flags: *//'
	;;
umount)
	umount "$M"
	;;
drop)
	sync
	echo 3 >/proc/sys/vm/drop_caches
	;;
seqwrite)
	# Writes MIB MiB of zeros and waits for COMMIT (or each sync write).
	mib=$1
	as rm -f "$M/seq"
	t=$(now)
	as dd if=/dev/zero of="$M/seq" bs=1M count="$mib" conv=fsync status=none
	s=$(since "$t")
	echo "seqwrite $(awk -v m="$mib" -v s="$s" 'BEGIN{printf "%.0f", m/s}') MiB/s ($s s)"
	;;
seqread)
	mib=$(($(stat -c %s "$M/seq") / 1048576))
	t=$(now)
	as dd if="$M/seq" of=/dev/null bs=1M status=none
	s=$(since "$t")
	echo "seqread $(awk -v m="$mib" -v s="$s" 'BEGIN{printf "%.0f", m/s}') MiB/s ($s s)"
	as rm -f "$M/seq"
	;;
untar)
	# TAR is uncompressed, on local disk, so decompression isn't timed.
	rm -rf "$M/tree"
	as mkdir "$M/tree"
	t=$(now)
	as tar xf "$1" -C "$M/tree"
	echo "untar $(since "$t") s"
	;;
gitcommit)
	cd "$M/tree"/*/
	t=$(now)
	as git init -q
	as git add -A
	as git commit -q -m tree
	echo "gitcommit $(since "$t") s"
	;;
gitstatus)
	cd "$M/tree"/*/
	t=$(now)
	n=$(as git status --porcelain | wc -l)
	echo "gitstatus $(since "$t") s ($n changes)"
	;;
find)
	t=$(now)
	n=$(as find "$M/tree" -size -1k | wc -l)
	echo "find $(since "$t") s ($n small entries)"
	;;
rm)
	t=$(now)
	as rm -rf "$M/tree"
	echo "rm $(since "$t") s"
	;;
dirops)
	# CREATE, WRITE, MKDIR, and RENAME, COUNT each, left in place for
	# server.sh syncs to classify; rm -rf $M/dirops afterward.
	count=$1
	as rm -rf "$M/dirops"
	as mkdir "$M/dirops"
	t=$(now)
	as sh -c 'cd "$1" && i=0; while [ $i -lt "$2" ]; do i=$((i + 1)); echo x >f$i; mkdir d$i; mv f$i g$i; done' sh "$M/dirops" "$count"
	echo "dirops $(since "$t") s"
	;;
fio)
	# 4 KiB direct I/O on a 256 MiB file: RW randread or randwrite.
	rw=$1 depth=$2 jobs=$3 secs=${4:-20}
	as fio --name=perf --directory="$M" --filename=fio.dat --size=256m --rw="$rw" \
		--bs=4k --direct=1 --ioengine=libaio --iodepth="$depth" --numjobs="$jobs" \
		--time_based --runtime="$secs" --group_reporting --output-format=json >"$WORK/fio.json"
	python3 -I -c '
import json, sys
j = json.load(open(sys.argv[1]))["jobs"][0]
d = j["read"] if sys.argv[2] == "randread" else j["write"]
print("fio-%s-qd%s-j%s %.0f IOPS (mean %.0f us, p99 %.0f us)" % (sys.argv[2], sys.argv[3], sys.argv[4],
    d["iops"], d["clat_ns"]["mean"] / 1000, d["clat_ns"]["percentile"]["99.000000"] / 1000))
' "$WORK/fio.json" "$rw" "$depth" "$jobs"
	;;
stat)
	# GETATTR round trips: mount with actimeo=0 so each stat asks the server.
	count=$1
	as touch "$M/statfile"
	as python3 -I -c '
import os, sys, time
p, n = sys.argv[1], int(sys.argv[2])
t = time.perf_counter()
for _ in range(n): os.stat(p)
print("stat %.0f us per call" % ((time.perf_counter() - t) / n * 1e6))
' "$M/statfile" "$count"
	;;
lookup)
	# LOOKUP round trips: names that don't exist, with lookupcache=none.
	count=$1
	as python3 -I -c '
import os, sys, time
d, n = sys.argv[1], int(sys.argv[2])
t = time.perf_counter()
for i in range(n):
    try: os.stat(os.path.join(d, "missing%d" % i))
    except FileNotFoundError: pass
print("lookup %.0f us per call" % ((time.perf_counter() - t) / n * 1e6))
' "$M" "$count"
	;;
*)
	usage
	;;
esac
