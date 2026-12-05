#!/bin/sh
# Starts and stops znfsd ITERATIONS times, unprivileged, with --no-portmap
# on spare loopback ports, counting `stop`s that fail and daemons that
# don't exit. See README.md.
set -u

znfsd=${1:?usage: loop.sh ZNFSD [ITERATIONS [BASE_PORT]]}
iterations=${2:-50}
base=${3:-42049}

dir=$(mktemp -d "${TMPDIR:-/tmp}/znfsd-stop.XXXXXX") || exit 1
trap 'rm -rf "$dir"' EXIT
mkdir "$dir/share"
set -- --config "$dir/znfsd.conf" --state "$dir/state" --bind 127.0.0.1

failed=0
hung=0
i=0
while [ "$i" -lt "$iterations" ]; do
    i=$((i + 1))
    "$znfsd" "$@" serve --no-portmap \
        --nfs-port "$base" --mount-port $((base + 1)) \
        --stat-port $((base + 2)) --lock-port $((base + 3)) \
        "$dir/share:ro:127.0.0.1" 2>"$dir/serve.err" &
    pid=$!

    # Until the control socket answers.
    tries=0
    until "$znfsd" "$@" activity >/dev/null 2>&1; do
        tries=$((tries + 1))
        if [ "$tries" -gt 100 ] || ! kill -0 "$pid" 2>/dev/null; then
            echo "iteration $i: the daemon didn't start:" >&2
            cat "$dir/serve.err" >&2
            kill -9 "$pid" 2>/dev/null
            wait "$pid" 2>/dev/null
            exit 1
        fi
        sleep 0.05
    done

    timeout 10 "$znfsd" "$@" stop >"$dir/stop.out" 2>&1
    status=$?
    if [ "$status" -ne 0 ]; then
        failed=$((failed + 1))
        echo "iteration $i: stop exited $status: $(cat "$dir/stop.out")" >&2
    fi

    # Until the daemon exits, at most 10 s.
    tries=0
    while kill -0 "$pid" 2>/dev/null; do
        tries=$((tries + 1))
        if [ "$tries" -gt 200 ]; then
            hung=$((hung + 1))
            echo "iteration $i: the daemon didn't exit; killed:" >&2
            cat "$dir/serve.err" >&2
            kill -9 "$pid" 2>/dev/null
            break
        fi
        sleep 0.05
    done
    wait "$pid" 2>/dev/null
done

echo "$iterations iterations: $failed stops failed, $hung daemons hung"
[ "$failed" -eq 0 ] && [ "$hung" -eq 0 ]
