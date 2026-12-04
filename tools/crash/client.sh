#!/bin/sh
# Linux client side of the crash-consistency audit, run as root; files are
# made and locked as the user perf (UID and GID 501). See README.md beside
# this file.
set -eu

M=/mnt/crash
E=/mnt/ext
WORK=/var/tmp/znfsd-crash
export HOME=$WORK

usage() {
	echo "usage: client.sh prep | mount SERVER | umount | populate DIR COUNT | list DIR | hold DIR... | held | lock FILE | trylock FILE | locked | block SERVER | unblock | ops DIR | verify DIR" >&2
	exit 2
}

as() { runuser -u perf -- env HOME="$HOME" "$@"; }

[ $# -ge 1 ] || usage
cmd=$1
shift
mkdir -p "$WORK"
chown perf:perf "$WORK" 2>/dev/null || true

case $cmd in
prep)
	# After tools/perf/client.sh prep, user, and the reboot it asks for: a
	# name of its own for NLM and NSM (both VMs boot as "terrarium").
	hostnamectl set-hostname fedora
	systemctl restart rpc-statd 2>/dev/null || true
	mkdir -p "$M" "$E"
	;;
mount)
	server=$1
	for d in "$M" "$E"; do mountpoint -q "$d" && umount "$d"; done
	mkdir -p "$M" "$E"
	mount -t nfs -o vers=3,proto=tcp "$server:/srv/crash" "$M"
	mount -t nfs -o vers=3,proto=tcp "$server:/srv/ext" "$E"
	grep -E " ($M|$E) " /proc/mounts
	;;
umount)
	umount "$M" "$E"
	;;
populate)
	# COUNT files in DIR, each holding its own path, for hold to check.
	dir=$1 count=$2
	as mkdir -p "$dir"
	as python3 -I -c '
import os, sys
d, n = sys.argv[1], int(sys.argv[2])
for i in range(n):
    p = os.path.join(d, "f%05d" % i)
    with open(p, "w") as f: f.write(p)
' "$dir" "$count"
	echo "populated $dir with $count"
	;;
list)
	# READDIRPLUS, from a cold cache, so its replies carry every handle.
	sync
	echo 3 >/proc/sys/vm/drop_caches
	n=$(as ls -l "$1" | wc -l)
	echo "listed $n"
	;;
hold)
	# Opens every regular file in each DIR (its handle from the reply that
	# found or made it, as the client caches it) and reads its first 4 KiB;
	# on SIGUSR1, reads each again through its open descriptor and reports
	# ok (the same bytes), stale, or WRONG (other bytes: another file, as
	# nothing changes the files meanwhile), to $WORK/held.txt.
	pkill -f '[z]nfsd-crash-holder' 2>/dev/null || true
	rm -f "$WORK/held.txt"
	as setsid python3 -I -c '
import errno, os, resource, signal, sys, time
hard = resource.getrlimit(resource.RLIMIT_NOFILE)[1]
resource.setrlimit(resource.RLIMIT_NOFILE, (hard, hard))
paths = []
for d in sys.argv[2:]:
    for n in sorted(os.listdir(d)):
        p = os.path.join(d, n)
        if os.path.isfile(p): paths.append(p)
fds = [(p, os.open(p, os.O_RDONLY)) for p in paths]
first = {p: os.pread(fd, 4096, 0) for p, fd in fds}
out = os.path.join(os.environ["HOME"], "held.txt")
def check(*_):
    counts = {"ok": 0, "stale": 0, "WRONG": 0, "other": 0}
    bad = []
    for p, fd in fds:
        try:
            raw = os.pread(fd, 4096, 0)
            got = raw.decode(errors="replace")
            k = "ok" if raw == first[p] else "WRONG"
        except OSError as e:
            k = "stale" if e.errno == errno.ESTALE else "other"
            got = errno.errorcode.get(e.errno, str(e.errno))
        counts[k] += 1
        if k != "ok": bad.append("%s %s %r" % (k, p, got[:60]))
    with open(out + ".tmp", "w") as f:
        f.write("held %d: %s\n" % (len(fds), ", ".join("%s %d" % kv for kv in counts.items())))
        for b in bad[:20]: f.write(b + "\n")
    os.rename(out + ".tmp", out)
signal.signal(signal.SIGUSR1, check)
print("holding %d" % len(fds), flush=True)
while True: time.sleep(3600)
' znfsd-crash-holder "$@" >"$WORK/hold.log" 2>&1 </dev/null &
	# Ready once its handler is in place; SIGUSR1 before then kills it.
	i=0
	while ! grep -q holding "$WORK/hold.log" && [ $i -lt 1200 ]; do i=$((i + 1)); sleep 0.1; done
	cat "$WORK/hold.log"
	;;
held)
	# Drops the client's caches so reads go to the server, then has the
	# holder check its files.
	sync
	echo 3 >/proc/sys/vm/drop_caches
	rm -f "$WORK/held.txt"
	pkill -USR1 -f '[z]nfsd-crash-holder'
	i=0
	while [ ! -e "$WORK/held.txt" ] && [ $i -lt 600 ]; do i=$((i + 1)); sleep 0.1; done
	cat "$WORK/held.txt" 2>/dev/null || echo "held: no report in 60 s"
	;;
lock)
	# An fcntl write lock on FILE, held by a sleeping process.
	pkill -f '[z]nfsd-crash-locker' 2>/dev/null || true
	as touch "$1"
	as setsid python3 -I -c '
import fcntl, sys, time
f = open(sys.argv[2], "r+")
fcntl.lockf(f, fcntl.LOCK_EX)
print("locked", flush=True)
while True: time.sleep(3600)
' znfsd-crash-locker "$1" >"$WORK/lock.log" 2>&1 </dev/null &
	i=0
	while ! grep -q locked "$WORK/lock.log" && [ $i -lt 100 ]; do i=$((i + 1)); sleep 0.1; done
	cat "$WORK/lock.log"
	;;
trylock)
	# Another process's try at the same lock: refused while the holder has
	# it (or the server is in grace, which the client waits out), else got.
	as timeout 150 python3 -I -c '
import fcntl, sys, time
f = open(sys.argv[1], "r+")
t = time.time()
try:
    fcntl.lockf(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    print("trylock got it after %.1f s" % (time.time() - t))
except OSError as e:
    print("trylock refused after %.1f s: %s" % (time.time() - t, e))
' "$1"
	;;
locked)
	# The holder, and what the kernel said of reclaims.
	pgrep -af '[z]nfsd-crash-locker' || echo "no locker"
	dmesg | grep -iE 'lockd|nfs|statd' | tail -5 || true
	;;
block)
	# Drops what this client sends to SERVER's NLM port, so it hears a
	# restart's notice but can't reclaim until unblock.
	nft add table inet crash
	nft add chain inet crash out '{ type filter hook output priority 0; }'
	nft add rule inet crash out ip daddr "$1" th dport 32803 drop
	;;
unblock)
	nft delete table inet crash
	;;
ops)
	# One of each change, each returning once its reply is in: CREATE,
	# MKDIR, RENAME, REMOVE, a FILE_SYNC WRITE (O_SYNC), and UNSTABLE
	# WRITEs then COMMIT (fsync). DIR is fresh; verify checks them.
	dir=$1
	as python3 -I -c '
import os, sys
d = sys.argv[1]
os.mkdir(d)
open(os.path.join(d, "old"), "w").close()
open(os.path.join(d, "gone"), "w").close()
os.sync()
# The changes under test, from here.
fd = os.open(os.path.join(d, "created"), os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644); os.close(fd)
os.mkdir(os.path.join(d, "made"))
os.rename(os.path.join(d, "old"), os.path.join(d, "renamed"))
os.unlink(os.path.join(d, "gone"))
fd = os.open(os.path.join(d, "filesync"), os.O_CREAT | os.O_WRONLY | os.O_SYNC, 0o644)
os.write(fd, b"filesync " * 1000); os.close(fd)
fd = os.open(os.path.join(d, "committed"), os.O_CREAT | os.O_WRONLY, 0o644)
os.write(fd, b"committed " * 100000); os.fsync(fd); os.close(fd)
print("ops done")
' "$dir"
	;;
verify)
	dir=$1
	as python3 -I -c '
import os, sys
d = sys.argv[1]
def check(name, ok): print("%-10s %s" % (name, "held" if ok else "LOST"))
j = lambda n: os.path.join(d, n)
check("create", os.path.isfile(j("created")))
check("mkdir", os.path.isdir(j("made")))
check("rename", os.path.isfile(j("renamed")) and not os.path.exists(j("old")))
check("remove", not os.path.exists(j("gone")))
def data(n, want):
    try: return open(j(n), "rb").read() == want
    except OSError: return False
check("filesync", data("filesync", b"filesync " * 1000))
check("commit", data("committed", b"committed " * 100000))
' "$dir"
	;;
*)
	usage
	;;
esac
