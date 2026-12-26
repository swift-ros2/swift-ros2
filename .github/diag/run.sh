#!/bin/bash
# run.sh: each variant with a limit; a run that does not end is sampled, then killed.
set -u
sw_vers; DevToolsSecurity -status; /usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate
out=$(mktemp -d)
variant() {
    local name=$1 options=$2 filter=$3 pid xc i
    echo "::group::$name"
    TSAN_OPTIONS="$options" swift test --skip-build --sanitize=thread --filter "$filter" > "$out/$name.log" 2>&1 &
    pid=$!
    for i in $(seq 1 60); do kill -0 $pid 2>/dev/null || break; sleep 1; done
    if kill -0 $pid 2>/dev/null; then
        echo "### $name: still running after ${i} s"
        ps -axo pid,ppid,stat,etime,%cpu,command | grep -E "xctest|atos|symbolizer|swift-package" | grep -v grep | cut -c1-200
        xc=$(pgrep -x xctest | head -1)
        sudo sample "$xc" 3 -file "$out/$name.sample" > /dev/null 2>&1
        sed -n '/^Call graph/,/^Total number/p' "$out/$name.sample" | cut -c1-240 | head -400
        for a in $(pgrep -x atos); do sudo sample "$a" 1 -file "$out/$name.atos" > /dev/null 2>&1; head -60 "$out/$name.atos"; done
        pkill -9 atos; pkill -9 -x xctest; sleep 1; kill $pid 2>/dev/null
    else
        wait $pid; echo "### $name: ended with $? after ${i} s"
    fi
    wait $pid 2>/dev/null
    echo "--- output"
    grep -v "Compiling\|Emitting" "$out/$name.log" | cut -c1-260 | tail -150
    echo "::endgroup::"
}
both='DDSClientDiscovery|DDSEndpointTeardown'
variant baseline "halt_on_error=1" "$both"
variant nosymbols "halt_on_error=1 symbolize=0" "$both"
variant nosymbols-go-on "halt_on_error=0 symbolize=0" "$both"
variant teardown-only "halt_on_error=1" "DDSEndpointTeardown"
exit 0
