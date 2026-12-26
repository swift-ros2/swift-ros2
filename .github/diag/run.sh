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
both='DDSClientDiscovery|DDSEndpointTeardown'
all='SubscriptionDelivery|ZenohTopicGraph|DDSEndpointTeardown|DDSClientDiscovery'
sudo tcpdump -i any -n -l 'udp and (dst port 27401 or dst port 27901)' > "$out/tcpdump" 2>&1 &
variant tsan-new-ci-filter new "$all" 90 --sanitize=thread
variant tsan-new-ci-filter-2 new "$all" 90 --sanitize=thread
variant tsan-old-both old "$both" 40 --sanitize=thread
variant tsan-old-reconfigure old "DomainReconfigure" 40 --sanitize=thread
variant tsan-new-reconfigure new "DomainReconfigure" 60 --sanitize=thread
echo "::group::plain build"; swift build --build-tests --scratch-path .build-plain 2>&1 | tail -2; echo "::endgroup::"
variant plain-old-both old "$both" 40 --scratch-path .build-plain
variant plain-old-reconfigure old "DomainReconfigure" 40 --scratch-path .build-plain
variant plain-new-dds new "SwiftROS2DDSTests" 120 --scratch-path .build-plain
sudo pkill tcpdump
echo "::group::tcpdump"; head -60 "$out/tcpdump"; echo "::endgroup::"
for i in en0; do ifconfig $i; done; netstat -rn -f inet | head -30
exit 0
