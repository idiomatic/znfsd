#!/bin/sh
# Server side of the crash-consistency audit, run as root in a Fedora VM:
# znfsd started plainly or under strace, which can SIGKILL it at the Nth
# call of a system call on one file; kills; database checks; whole-VM
# crashes. See README.md beside this file.
set -eu

EXPORT=/srv/crash
EXT=/srv/ext
STATE=/var/lib/znfsd-crash
DB=$STATE/znfsd.db
SOCK=/run/znfsd-crash.sock
LOG=$STATE/znfsd.log
EVIDENCE=$STATE/evidence
CLIENTS=${CLIENTS:-192.168.213.0/24}
BIN=${BIN:-/usr/local/bin/znfsd}

usage() {
	echo "usage: server.sh prep | storage | start [SYSCALL WHEN FILE] | attach SYSCALL WHEN FILE | kill | wait-dead SECONDS | unregister | check [LABEL] | sql SQL | pad COUNT | save | restore STATE | monitor NAME ADDRESS | trace SECONDS | crash" >&2
	exit 2
}

[ $# -ge 1 ] || usage
cmd=$1
shift

# ONC RPC programs znfsd registers: NFS, MOUNT, NLM, and NSM.
programs="100003 100005 100021 100024"

case $cmd in
prep)
	# As tools/perf/server.sh prep: resolve through 1.1.1.1 over the NAT
	# interface, as the named network's DNS doesn't answer.
	route=$(ip route show default | grep 'dev enp0s2' | head -1 || true)
	[ -z "$route" ] || ip route del $route
	sed -i 's/^hosts:.*/hosts: files dns myhostname/' /etc/nsswitch.conf
	rm -f /etc/resolv.conf
	echo nameserver 1.1.1.1 >/etc/resolv.conf
	timeout 600 dnf -y -q install nfs-utils rpcbind strace sqlite >/dev/null
	hostnamectl set-hostname server
	getent group perf >/dev/null || groupadd -g 501 perf
	id perf >/dev/null 2>&1 || useradd -u 501 -g 501 -M -N -s /sbin/nologin perf
	;;
storage)
	# The durability export on the root file system (btrfs on the virtio
	# disk, no loop device), and an ext4 one on a loop device, which reuses
	# inode numbers, for checking that old handles never reach new files.
	# The loop device isn't set up again at boot; run this after a crash.
	mkdir -p "$STATE" "$EXPORT" "$EXT"
	chown 501:501 "$EXPORT"
	if ! mountpoint -q "$EXT"; then
		img=$STATE/ext.img
		[ -e "$img" ] || { truncate -s 256M "$img" && mkfs.ext4 -q "$img"; }
		mount -o loop "$img" "$EXT"
	fi
	chown 501:501 "$EXT"
	for d in "$EXPORT" "$EXT"; do echo "$d $(findmnt -no SOURCE,FSTYPE,OPTIONS -T "$d")"; done
	;;
start)
	# Starts znfsd detached, appending to $LOG; with SYSCALL WHEN FILE, under
	# strace, which kills it with SIGKILL on entering the WHENth SYSCALL on
	# FILE (strace's -P), so the call doesn't happen.
	mkdir -p "$STATE"
	systemctl start rpcbind
	args="--db $DB --socket $SOCK serve --web 127.0.0.1:8049 $EXPORT:rw:$CLIENTS $EXT:rw:$CLIENTS"
	echo "=== start $(date +%T.%N) ${1:+inject $1 #$2 on $3}" >>"$LOG"
	if [ $# -eq 3 ]; then
		# shellcheck disable=SC2086
		setsid strace -f -qq -o "$STATE/strace.log" -e trace="$1" -e inject="$1:signal=KILL:when=$2" -P "$3" \
			"$BIN" $args >>"$LOG" 2>&1 </dev/null &
	else
		# shellcheck disable=SC2086
		setsid "$BIN" $args >>"$LOG" 2>&1 </dev/null &
	fi
	# Ready once the daemon answers (activity needs it), or gone.
	i=0
	while [ $i -lt 100 ]; do
		i=$((i + 1))
		sleep 0.1
		pidof znfsd >/dev/null || { echo "znfsd: exited"; tail -5 "$LOG"; exit 1; }
		"$BIN" --db "$DB" --socket "$SOCK" activity >/dev/null 2>&1 && break
	done
	echo "znfsd $(pidof znfsd)"
	;;
kill)
	# SIGKILL, then forget its registrations, which a killed znfsd leaves.
	pids=$(pidof znfsd || true)
	[ -z "$pids" ] || kill -KILL $pids
	sh "$0" wait-dead 5
	sh "$0" unregister
	;;
wait-dead)
	i=0
	while pidof znfsd >/dev/null; do
		i=$((i + 1))
		[ $i -le $(($1 * 10)) ] || { echo "znfsd: still running"; exit 1; }
		sleep 0.1
	done
	;;
attach)
	# Attaches strace to the running znfsd, which then kills it on entering
	# the WHENth SYSCALL on FILE, counted per thread from now; FILE may be
	# the WAL, to kill just after a change and before its stored paths.
	setsid strace -f -qq -o "$STATE/strace.log" -e trace="$1" -e inject="$1:signal=KILL:when=$2" -P "$3" \
		-p "$(pidof znfsd)" >/dev/null 2>&1 </dev/null &
	sleep 1
	echo attached
	;;
unregister)
	for p in $programs; do
		for v in 1 2 3 4; do rpcinfo -d "$p" "$v" 2>/dev/null || true; done
	done
	;;
check)
	# Copies the database files as they are (evidence), then opens the copy,
	# which recovers its WAL, and checks it; the live files stay untouched
	# for znfsd's next start to recover.
	label=${1:-check}
	dir=$EVIDENCE/$label
	rm -rf "$dir"
	mkdir -p "$dir"
	for f in "$DB" "$DB-wal" "$DB-shm"; do [ -e "$f" ] && cp -p "$f" "$dir/"; done
	echo "files: $(cd "$dir" && ls -l --time-style=+ | awk 'NR>1{printf "%s %s; ", $NF, $5}')"
	sqlite3 "$dir/znfsd.db" <<-EOF
		.mode list
		SELECT 'integrity ' || group_concat(integrity_check, ', ') FROM pragma_integrity_check;
		SELECT 'user_version ' || user_version FROM pragma_user_version;
		SELECT 'nsm_state ' || coalesce((SELECT state FROM nsm WHERE id = 1), 'none');
		SELECT 'monitors ' || coalesce(group_concat(name || '@' || address, ' '), '') FROM monitors;
		SELECT 'mounts ' || coalesce(group_concat(host || ':' || path, ' '), '') FROM mounts;
		SELECT 'file_handles ' || count(*) FROM file_handles;
		SELECT 'tables ' || group_concat(name, ' ') FROM sqlite_master WHERE type = 'table';
	EOF
	;;
sql)
	# Runs SQL on a copy, as check does, leaving the live files alone.
	tmp=$STATE/sql
	rm -rf "$tmp"
	mkdir -p "$tmp"
	for f in "$DB" "$DB-wal" "$DB-shm"; do [ -e "$f" ] && cp -p "$f" "$tmp/"; done
	sqlite3 "$tmp/znfsd.db" "$1"
	;;
pad)
	# COUNT made-up rows in a schema 6 database's file_handles, so its
	# migration runs long enough to kill midway; znfsd must be stopped.
	sqlite3 "$DB" "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < $1)
		INSERT INTO file_handles (fsid, inode, path) SELECT 'ffffffffffffffffffffffffffffffff', i, '/srv/crash/pad/' || printf('%08d', i) FROM n;
		PRAGMA wal_checkpoint(TRUNCATE);"
	;;
save)
	# Keeps the stopped daemon's database as the starting point for restore.
	rm -rf "$STATE/saved"
	mkdir -p "$STATE/saved"
	cp -p "$DB"* "$STATE/saved/"
	;;
restore)
	# Puts the saved database back with NSM state STATE (odd, and above any
	# the client has seen, so its statd takes the next notice as news).
	rm -f "$DB" "$DB-wal" "$DB-shm"
	cp -p "$STATE/saved/"* "$STATE/"
	sqlite3 "$DB" "UPDATE nsm SET state = $1; PRAGMA wal_checkpoint(TRUNCATE);" >/dev/null
	rm -f "$DB-wal" "$DB-shm"
	;;
monitor)
	# A monitored host that never answers, as a crashed client, which keeps
	# the next start's notices retrying (and its grace period on); znfsd
	# must be stopped.
	sqlite3 "$DB" "INSERT OR IGNORE INTO monitors (name, address) VALUES ('$1', '$2');"
	;;
trace)
	# znfsd's writes and syncs on its database and renames, in order, for
	# SECONDS, to choose WHEN for start's and attach's injections.
	timeout -s INT "$1" strace -f -qq -y -o "$STATE/trace.log" -e trace=pwrite64,fsync,renameat,renameat2 \
		-p "$(pidof znfsd)" || true
	sed -E 's/\(([0-9]+)<([^>]*)>.*/ \2/' "$STATE/trace.log" | uniq -c
	;;
crash)
	# Reboots at once, syncing nothing, as a power loss would leave the
	# guest's disk (the host's own cache aside). The exec's connection
	# drops; wait for the guest to come back.
	echo b >/proc/sysrq-trigger
	;;
*)
	usage
	;;
esac
