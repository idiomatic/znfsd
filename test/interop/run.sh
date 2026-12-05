#!/bin/sh
# Interoperability tests: Linux's own NFS client, and znfst, against a
# running znfsd. See README.md in this directory. Run as root on Fedora or
# Alpine:
#
#     test/interop/run.sh [PATH/TO/znfsd [PATH/TO/znfst]]
#
# The kernel-client tests are skipped when this host can't mount NFS;
# INTEROP_REQUIRE_KERNEL=1 makes that a failure instead.

set -u
BIN=${1:-./zig-out/bin/znfsd}
case $BIN in /*) ;; *) BIN=$PWD/$BIN ;; esac
ZNFST=${2:-$(dirname "$BIN")/znfst}
case $ZNFST in /*) ;; *) ZNFST=$PWD/$ZNFST ;; esac
if [ "$(id -u)" != 0 ]; then
    echo "run.sh: run as root" >&2
    exit 1
fi
for f in "$BIN" "$ZNFST"; do
    [ -x "$f" ] || { echo "run.sh: no $f; zig build && zig build torture" >&2; exit 1; }
done
# Canonical, as exports are named.
W=$(cd "$(mktemp -d)" && pwd -P)
# Callers other than root (znfst's 4242) must reach the exports in it.
chmod 755 "$W"
M=$W/mnt
M2=$W/mnt2
# The server's network namespace, and the veth pair joining it to ours.
NETNS=znfsd-interop
SRV=10.99.0.1
CLI=10.99.0.2
NS=      # set once the namespace is up
CPM=     # the client side's portmapper, if we started it
PMP=     # the server side's `znfsd portmap`
SP=      # znfsd serve
STATD=   # whether we started rpc.statd
npass=0
nfail=0
nskip=0
nxfail=0

Z() { "$BIN" --config "$W/znfsd.conf" --state "$W/state" "$@"; }

# IN COMMAND...: runs COMMAND on the server's side: in its namespace, if any.
IN() {
    if [ -n "$NS" ]; then ip netns exec "$NS" "$@"; else "$@"; fi
}

cleanup() {
    for m in "$M" "$M2"; do umount -f -l "$m" 2>/dev/null; done
    if [ -n "$SP" ]; then
        Z stop >/dev/null 2>&1
        kill "$SP" 2>/dev/null
        wait "$SP" 2>/dev/null
    fi
    [ -n "$PMP" ] && kill "$PMP" 2>/dev/null
    [ -n "$CPM" ] && kill "$CPM" 2>/dev/null
    [ -n "$STATD" ] && pkill -x rpc.statd 2>/dev/null
    if [ -n "$NS" ]; then
        ip link del zi0 2>/dev/null
        ip netns del "$NS" 2>/dev/null
    fi
    rm -rf "$W"
}
trap cleanup EXIT
trap 'exit 1' INT TERM

# t NAME FUNCTION: runs FUNCTION, reports PASS or FAIL with its output tail.
t() {
    name=$1
    shift
    if "$@" >"$W/out.$name" 2>&1; then
        npass=$((npass + 1))
        echo "PASS $name"
    else
        nfail=$((nfail + 1))
        echo "FAIL $name"
        tail -n 8 "$W/out.$name" | sed 's/^/     | /'
    fi
}

skip() { # NAME WHY
    nskip=$((nskip + 1))
    echo "SKIP $1: $2"
}

# skip_kernel WHY: a skip, or a failure when the kernel tests are required.
skip_kernel() {
    if [ -n "${INTEROP_REQUIRE_KERNEL:-}" ]; then
        nfail=$((nfail + 1))
        echo "FAIL kernel client: $1"
    else
        skip "kernel client" "$1"
    fi
}

# znfst's run: its failures (and expected ones) shown, its summary kept.
znfst_run() {
    "$ZNFST" "$@" >"$W/znfst.out" 2>&1
    s=$?
    grep -E '^(FAIL|XPASS|XFAIL) ' "$W/znfst.out"
    tail -n 1 "$W/znfst.out"
    x=$(sed -n 's/.* \([0-9][0-9]*\) expected failures$/\1/p' "$W/znfst.out")
    nxfail=$((nxfail + ${x:-0}))
    return $s
}

wait_for() { # WHAT COMMAND...: up to 10 s
    what=$1
    shift
    n=0
    until "$@" >/dev/null 2>&1; do
        n=$((n + 1))
        if [ $n -gt 100 ]; then
            echo "$what did not start"
            return 1
        fi
        sleep 0.1
    done
}

start_server() {
    # Not through Z or IN's subshell: $! must be znfsd itself (ip netns
    # exec execs it).
    if [ -n "$NS" ]; then
        ip netns exec "$NS" "$BIN" --config "$W/znfsd.conf" --state "$W/state" \
            --bind 0.0.0.0 serve >"$W/server.log" 2>&1 &
    else
        "$BIN" --config "$W/znfsd.conf" --state "$W/state" \
            --bind 0.0.0.0 serve >"$W/server.log" 2>&1 &
    fi
    SP=$!
    n=0
    until Z activity >/dev/null 2>&1; do
        n=$((n + 1))
        if [ $n -gt 100 ] || ! kill -0 "$SP" 2>/dev/null; then
            echo "znfsd did not start:"
            cat "$W/server.log"
            exit 1
        fi
        sleep 0.1
    done
}

nfs_mount() { # PATH MOUNTPOINT OPTIONS
    timeout 60 mount -t nfs -o "vers=3,tcp,retry=0,$3" "$SRV:$1" "$2"
}

# ---------------------------------------------------------------- tests

znfst_own_server() {
    cd "$W" || return 1
    if [ -n "$CPM_UP" ]; then
        znfst_run --server "$BIN" --locking
    else
        znfst_run --server "$BIN"
    fi
}

znfst_target() {
    cd "$W" || return 1
    znfst_run --target "$SRV" --profile znfsd \
        --nfs-port 2049 --mount-port 20048 --nlm-port 32803 --nsm-port 32765 \
        --rw "$W/t/rw" --nested "$W/t/rw/outer/nested" --ro "$W/t/ro" \
        --all "$W/t/all" --v4only "$W/t/v4only" --hidden "$W/t/hidden" \
        --uid 4242 --gid 4242 --nobody "$(id -u nobody)"
}

kernel_cp_a() {
    mkdir -p "$W/src/a/b"
    i=1
    while [ $i -le 50 ]; do echo "$i" >"$W/src/a/b/f$i"; i=$((i + 1)); done
    head -c 5000000 /dev/urandom >"$W/src/a/big"
    cp -a "$W/src/a" "$M/cp" && diff -r "$W/src/a" "$M/cp"
}

kernel_rsync() {
    rsync -a "$W/src/a/" "$M/rs/" && diff -r "$W/src/a" "$M/rs"
}

kernel_git_clone() {
    r="$W/repo"
    git init -q "$r" && echo x >"$r/f" && git -C "$r" add f &&
        git -C "$r" -c user.name=a -c user.email=a@b commit -qm x &&
        git clone -q "$r" "$M/gitc" && [ -z "$(git -C "$M/gitc" status --porcelain)" ] &&
        git -C "$M/gitc" fsck
}

kernel_dd() {
    dd if=/dev/urandom of="$W/big" bs=1M count=200 2>/dev/null &&
        dd if="$W/big" of="$M/big" bs=1M conv=fsync &&
        dd if=/dev/urandom of="$M/small" bs=512 count=4000 &&
        cmp "$W/big" "$M/big" && cmp "$M/big" "$W/exp/big" &&
        dd if="$M/small" of=/dev/null bs=100
}

kernel_truncate_touch() {
    truncate -s 10M "$M/tr" && [ "$(stat -c %s "$M/tr")" = 10485760 ] &&
        truncate -s 100 "$M/tr" && [ "$(stat -c %s "$M/tr")" = 100 ] &&
        [ "$(stat -c %s "$W/exp/tr")" = 100 ] &&
        touch -d '2020-01-02 03:04:05' "$M/tt" &&
        [ "$(stat -c %y "$M/tt" | cut -c1-19)" = '2020-01-02 03:04:05' ] &&
        [ "$(stat -c %y "$W/exp/tt" | cut -c1-19)" = '2020-01-02 03:04:05' ]
}

# ls reports errors on stderr and may still exit 0.
kernel_ls_l_and_df() {
    err=$( (ls -l "$M/cp" >/dev/null; ls -ld "$M/cp/big" >/dev/null) 2>&1)
    echo "$err"
    [ -z "$err" ] && df "$M" && df "$M" | grep -q "$SRV:"
}

kernel_rename() {
    mkdir "$M/d1" && touch "$M/d1/f" && mv "$M/d1" "$M/d2" && [ -e "$M/d2/f" ] &&
        [ -e "$W/exp/d2/f" ] && [ ! -e "$W/exp/d1" ] &&
        echo r >"$M/r1" && mv "$M/r1" "$M/d2/r2" && [ "$(cat "$W/exp/d2/r2")" = r ]
}

kernel_rm_rf() {
    n=1
    while [ $n -le 4 ]; do
        git clone -q "$W/repo" "$M/g$n" && rm -rf "${M:?}/g$n" || return 1
        n=$((n + 1))
    done
    rm -rf "${M:?}/cp" "${M:?}/rs" "${M:?}/gitc" "${M:?}/d2" &&
        [ ! -e "$W/exp/cp" ] && [ ! -e "$W/exp/g1" ] && [ ! -e "$W/exp/g4" ] &&
        [ ! -e "$W/exp/gitc" ]
}

kernel_unexported_refused() {
    ! nfs_mount "$W/late" "$M2" nolock
}

# The daemon's own: `export add` through its control socket, at once.
export_add_through_daemon() {
    Z export add "$W/late" "$CLI" rw squash=none &&
        grep -q "^export $W/late " "$W/znfsd.conf" &&
        Z activity | grep -q "\"$W/late\""
}

# A hand edit applies without a restart: `activity` rereads a changed file.
hand_edit_applies() {
    printf 'export %s %s rw squash=none # by hand\n' "$W/hand" "$CLI" >>"$W/znfsd.conf" &&
        Z activity | grep -q "\"$W/hand\""
}

# A bad edit is reported with its line, by commands and in the daemon's
# log, and the rules in force stay.
bad_edit_keeps_rules() {
    echo 'skynet everything' >>"$W/znfsd.conf"
    out=$(Z export list 2>&1)
    s=$?
    echo "$out"
    Z activity | grep -q "\"$W/hand\""
    kept=$?
    sed -i '/^skynet/d' "$W/znfsd.conf"
    [ $s = 1 ] && [ $kept = 0 ] && echo "$out" | grep -q 'znfsd.conf:[0-9]*: skynet' &&
        grep -q 'znfsd.conf:[0-9]*: skynet' "$W/server.log" &&
        grep -q 'not put in force; the rules in force stay' "$W/server.log"
}

kernel_mount_sees_added_export() {
    nfs_mount "$W/late" "$M2" nolock && [ "$(cat "$M2/f")" = late ] &&
        echo w >"$M2/w" && [ "$(cat "$W/late/w")" = w ] && umount "$M2"
}

kernel_mount_sees_hand_edit() {
    nfs_mount "$W/hand" "$M2" nolock && [ "$(cat "$M2/f")" = hand ] && umount "$M2"
}

# Requests reread a changed file too, once a second has passed since the
# last check: the mount's own calls put this export in force.
kernel_mount_rereads_hand_edit() {
    printf 'export %s %s rw squash=none\n' "$W/hand2" "$CLI" >>"$W/znfsd.conf" &&
        sleep 2 && nfs_mount "$W/hand2" "$M2" nolock &&
        [ "$(cat "$M2/f")" = hand2 ] && umount "$M2"
}

kernel_flock() {
    ( exec 9>"$M/lock" && flock -n 9 ) &&
        ( exec 9>"$M/lock2" && flock -n 9 && ( exec 8>"$M/lock2" && ! flock -n 8 ) )
}

kernel_fcntl_lock() {
    cat >"$W/lock.py" <<'PY'
import fcntl, os, sys
f = open(sys.argv[1], "w")
fcntl.lockf(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
pid = os.fork()
if pid == 0:
    g = open(sys.argv[1], "w")
    try:
        fcntl.lockf(g, fcntl.LOCK_EX | fcntl.LOCK_NB)
        os._exit(1)
    except OSError:
        os._exit(0)
_, st = os.waitpid(pid, 0)
sys.exit(os.WEXITSTATUS(st))
PY
    python3 -I "$W/lock.py" "$M/plock"
}

# A lock held from the mount shows in `lock list`, and goes when released.
kernel_lock_listed() {
    flock "$M/held" -c 'touch '"$W"'/holding; sleep 3' &
    hp=$!
    n=0
    while [ ! -e "$W/holding" ] && [ $n -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
    held=$(Z lock list)
    wait "$hp"
    after=$(Z lock list)
    echo "while held:"
    echo "$held"
    echo "after:"
    echo "$after"
    echo "$held" | grep -q held && ! echo "$after" | grep -q held
}

# ---------------------------------------------------------------- run

mkdir -p "$M" "$M2" "$W/exp" "$W/late" "$W/hand" "$W/hand2" "$W/t/rw/outer/nested" \
    "$W/t/ro" "$W/t/all" "$W/t/v4only" "$W/t/hidden"
echo late >"$W/late/f"
echo hand >"$W/hand/f"
echo hand2 >"$W/hand2/f"
echo read-only >"$W/t/ro/file"
# znfst calls as 4242, who must be able to write in the exports.
chmod 777 "$W/t/rw" "$W/t/rw/outer" "$W/t/rw/outer/nested" "$W/t/all" \
    "$W/t/v4only" "$W/t/hidden"

# This side's portmapper, for the kernel client's lockd and statd, and
# for znfst --server --locking: the one running, else the host's rpcbind,
# else `znfsd portmap`.
CPM_UP=
if command -v rpcinfo >/dev/null && rpcinfo -p 127.0.0.1 >/dev/null 2>&1; then
    CPM_UP=1
    echo "portmapper: the one running"
elif command -v rpcbind >/dev/null; then
    rpcbind -f >"$W/rpcbind.log" 2>&1 &
    CPM=$!
    wait_for rpcbind rpcinfo -p 127.0.0.1 && CPM_UP=1
    echo "portmapper: rpcbind"
else
    "$BIN" portmap >"$W/portmap-client.log" 2>&1 &
    CPM=$!
    sleep 1
    kill -0 "$CPM" 2>/dev/null && CPM_UP=1
    echo "portmapper: znfsd portmap"
fi

echo "== znfst against a znfsd of its own"
t znfst-own-server znfst_own_server
tail -n 1 "$W/out.znfst-own-server" | sed 's/^/     /'

# The server gets a network namespace of its own, so its NLM and NSM
# don't collide with the kernel client's lockd and statd at this side's
# portmapper, and `znfsd portmap` serves it there. A run that was killed
# may have left them behind.
ip link del zi0 2>/dev/null
ip netns del "$NETNS" 2>/dev/null
if ip netns add "$NETNS" 2>"$W/netns.log" &&
    NS=$NETNS &&
    ip link add zi0 type veth peer name zi1 &&
    ip link set zi1 netns "$NS" &&
    ip addr add "$CLI/24" dev zi0 && ip link set zi0 up &&
    IN ip addr add "$SRV/24" dev zi1 && IN ip link set zi1 up &&
    IN ip link set lo up 2>>"$W/netns.log"; then
    # Not through IN, whose subshell $! would name: ip netns exec execs
    # znfsd, so cleanup's kill reaches it.
    ip netns exec "$NS" "$BIN" --bind 0.0.0.0 portmap >"$W/portmap.log" 2>&1 &
    PMP=$!
    sleep 1
    if ! kill -0 "$PMP" 2>/dev/null; then
        echo "znfsd portmap did not start:"
        cat "$W/portmap.log"
        exit 1
    fi
    echo "server: in network namespace $NS at $SRV, with znfsd portmap"
else
    echo "server: on loopback (no network namespace: $(tail -n 1 "$W/netns.log"))"
    [ -n "$NS" ] && ip netns del "$NS" 2>/dev/null
    NS=
    SRV=127.0.0.1
    CLI=127.0.0.1
    if [ -z "$CPM_UP" ]; then
        echo "no portmapper for the server"
        exit 1
    fi
fi

if ! { Z export add "$W/exp" "$CLI" rw squash=none &&
    Z export add "$W/t/rw" '*' rw &&
    Z export add "$W/t/rw/outer/nested" '*' rw &&
    Z export add "$W/t/ro" '*' ro &&
    Z export add "$W/t/all" '*' rw squash=all &&
    Z export add "$W/t/v4only" "$CLI" rw &&
    Z export add "$W/t/hidden" 192.0.2.1 rw; } >/dev/null; then
    echo "export add failed"
    exit 1
fi
start_server

echo "== znfst against the running server"
t znfst-target znfst_target
tail -n 1 "$W/out.znfst-target" | sed 's/^/     /'

echo "== kernel NFS client, nolock"
KERNEL=
modprobe nfs 2>/dev/null
if ! grep -qw nfs /proc/filesystems || ! command -v mount.nfs >/dev/null; then
    skip_kernel "no NFS client here (need root, the host's nfs module, a privileged container, and nfs-utils)"
elif ! nfs_mount "$W/exp" "$M" nolock >"$W/out.mount" 2>&1; then
    skip_kernel "mount failed: $(cat "$W/out.mount")"
else
    KERNEL=1
    t kernel-cp-a kernel_cp_a
    t kernel-rsync kernel_rsync
    t kernel-git-clone kernel_git_clone
    t kernel-dd kernel_dd
    t kernel-truncate-touch kernel_truncate_touch
    t kernel-ls-l-and-df kernel_ls_l_and_df
    t kernel-rename kernel_rename
    t kernel-rm-rf kernel_rm_rf
    t kernel-unexported-refused kernel_unexported_refused
    umount "$M"
fi

echo "== control socket"
t export-add-through-daemon export_add_through_daemon
t hand-edit-applies hand_edit_applies
t bad-edit-keeps-rules bad_edit_keeps_rules
if [ -n "$KERNEL" ]; then
    t kernel-mount-sees-added-export kernel_mount_sees_added_export
    t kernel-mount-sees-hand-edit kernel_mount_sees_hand_edit
    t kernel-mount-rereads-hand-edit kernel_mount_rereads_hand_edit
fi

echo "== kernel NFS client, lock (NLM)"
if [ -z "$KERNEL" ]; then
    skip "kernel locks" "no kernel client"
elif [ -z "$NS" ]; then
    skip_kernel "locks need the server in a network namespace of its own"
elif [ -z "$CPM_UP" ]; then
    skip_kernel "locks need a portmapper on the client's side"
else
    if ! pidof rpc.statd >/dev/null 2>&1; then
        rpc.statd --no-notify >"$W/statd.log" 2>&1 && STATD=1
    fi
    if ! nfs_mount "$W/exp" "$M" lock >"$W/out.mount" 2>&1; then
        nfail=$((nfail + 1))
        echo "FAIL kernel-mount-lock: $(cat "$W/out.mount")"
    else
        t kernel-flock kernel_flock
        if command -v python3 >/dev/null; then
            t kernel-fcntl-lock kernel_fcntl_lock
        else
            skip kernel-fcntl-lock "no python3"
        fi
        t kernel-lock-listed kernel_lock_listed
        umount "$M"
    fi
fi

echo
echo "$npass passed, $nfail failed, $nskip skipped ($nxfail of znfst's cases expected failures)"
if [ "$nfail" -gt 0 ]; then
    echo "--- server log"
    tail -n 30 "$W/server.log"
    exit 1
fi
