#!/bin/bash
# run.sh: each variant with a limit; a run that does not end is sampled, then killed.
set -u
out=$(mktemp -d)
variant() {
    local name=$1 old=$2 filter=$3 limit=$4 pid xc i t0=$SECONDS
    shift 4
    echo "::group::$name"
    (
        if [ "$old" = old ]; then export DIAG_OLD=1; fi
        export TSAN_OPTIONS=halt_on_error=1
        exec swift test --skip-build "$@" --filter "$filter"
    ) > "$out/$name.log" 2>&1 &
    pid=$!
    for i in $(seq 1 "$limit"); do kill -0 $pid 2>/dev/null || break; sleep 1; done
    if kill -0 $pid 2>/dev/null; then
        echo "### $name: STILL RUNNING after $((SECONDS - t0)) s"
        xc=$(pgrep -x xctest | head -1)
        sudo sample "$xc" 2 -file "$out/$name.sample" > /dev/null 2>&1
        grep -E "Thread_|__recvmsg|dds_init|join_thread|poll|select" "$out/$name.sample" | sed 's/   */ /g' | cut -c1-160 | head -40
        pkill -9 -x xctest; sleep 1; kill $pid 2>/dev/null
        wait $pid 2>/dev/null
    else
        wait $pid; echo "### $name: ended with $? after $((SECONDS - t0)) s"
    fi
    grep -E "Test Case|Executed|dds_bridge|WARNING|SUMMARY|error|failed" "$out/$name.log" | cut -c1-200 | tail -60
    echo "::endgroup::"
}
sudo tcpdump -i en0 -n -l 'udp and dst net 239.0.0.0/8' > "$out/tcpdump-en0" 2>&1 &
sudo tcpdump -i lo0 -n -l 'udp and dst net 239.0.0.0/8' > "$out/tcpdump-lo0" 2>&1 &
sleep 2
plain="--scratch-path .build"
variant probe-1 new DiagMulticastTests 60 $plain
grep '###' "$out/probe-1.log"
variant probe-2 new DiagMulticastTests 60 $plain
grep '###' "$out/probe-2.log"
variant new-dds-serial new SwiftROS2DDSTests 180 $plain
variant new-dds-serial-2 new SwiftROS2DDSTests 180 $plain
variant old-both old 'DDSClientDiscovery|DDSEndpointTeardown' 40 $plain
sudo pkill tcpdump; sleep 1
for f in en0 lo0; do echo "## tcpdump $f"; tail -n +1 "$out/tcpdump-$f" | head -60; done
exit 0
