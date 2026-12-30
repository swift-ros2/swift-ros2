#!/bin/bash
# The first call of a client that starts after another client ended without a word.
#
# A server on rmw_fastrtps_cpp keeps a reply until every reader matched with its reply writer
# has acknowledged it. A client process that is killed stays matched until its lease is over
# (10 s for CycloneDDS), so for that long the writer holds older replies, and Fast DDS then
# sends a new reader a gap and a heartbeat ahead of that reader's first reply, a heartbeat
# that already counts the reply. A volatile reader of CycloneDDS that has not heard that
# writer's heartbeat before starts after it and never takes the reply. The reply reader of
# swift-ros2 asks the writer for it instead, on a CycloneDDS with swift-ros2's patch; on any
# other CycloneDDS this check fails.
#
# usage, as the command of check.sh with ROS2_HOST_SERVICES=1:
#   check.sh rmw_fastrtps_cpp killed-client.sh <rounds> swift test --skip-build [--scratch-path <dir>]
# Each round runs HostServiceTests/testTheFirstCallOfANewClient twice: once as the client
# that ends in the middle of its calls (the test ends its process itself, which leaves the
# host what a SIGKILL leaves it), and once with one call, which has to be answered.
set -uo pipefail

rounds=${1:?usage: killed-client.sh <rounds> <test command...>}
shift
[ $# -gt 0 ] || { echo "usage: killed-client.sh <rounds> <test command...>" >&2; exit 2; }
test=HostServiceTests/testTheFirstCallOfANewClient
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

failed=0
for round in $(seq "$rounds"); do
  ROS2_HOST_FIRST_CALLS=1000 ROS2_HOST_ENDS_AFTER_CALLS=${KILLED_CLIENT_CALLS:-100} "$@" --filter "$test" \
    > "$work/killed" 2>&1
  if ! grep -q "ended without a word" "$work/killed"; then
    cat "$work/killed"
    echo "round $round: the first client did not end in the middle of its calls"
    failed=1
  fi
  ROS2_HOST_FIRST_CALLS=1 "$@" --filter "$test" > "$work/next" 2>&1
  # XCTest prints 'Class.test' on Linux and '-[Module.Class test]' on macOS.
  if grep -qE "testTheFirstCallOfANewClient\]?' passed" "$work/next"; then
    echo "round $round: the first call after a killed client was answered"
  else
    cat "$work/next"
    echo "round $round: the first call after a killed client got no answer"
    failed=1
  fi
done
exit $failed
