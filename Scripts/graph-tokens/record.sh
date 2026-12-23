#!/bin/bash
# Record the liveliness tokens rmw_zenoh_cpp declares for the nodes of graph_node.py, and what
# rclpy reports of the same nodes, as a fixture of ZenohEntityTokenGoldenTests.
#
# usage: record.sh <distro> > Tests/SwiftROS2WireTests/Fixtures/rmw_zenoh_graph_tokens_<distro>.txt
#
# Run it in a shell where the ROS 2 distribution is set up and rmw_zenoh_cpp, tf2_msgs and
# std_srvs are installed. ZENOH_PYTHON is a python3 that has PyPI's eclipse-zenoh (default:
# python3), PORT the router's port on 127.0.0.1 (default: 7547).
set -eo pipefail

distro=${1:?usage: record.sh <distro>}
here=$(cd "$(dirname "$0")" && pwd)
port=${PORT:-7547}
router=$(ros2 pkg prefix rmw_zenoh_cpp)/lib/rmw_zenoh_cpp/rmw_zenohd
version=$(ros2 pkg xml rmw_zenoh_cpp -t version)
log=$(mktemp -d)
export RMW_IMPLEMENTATION=rmw_zenoh_cpp ROS_DOMAIN_ID=123

ZENOH_CONFIG_OVERRIDE="listen/endpoints=[\"tcp/127.0.0.1:$port\"]" "$router" > "$log/router" 2>&1 &
router_pid=$!
export ZENOH_CONFIG_OVERRIDE="connect/endpoints=[\"tcp/127.0.0.1:$port\"]"
sleep 2
python3 "$here/graph_node.py" > "$log/node" 2>&1 &
node_pid=$!
# SIGKILL: some versions of the router and of rclpy do not end on SIGTERM.
trap 'kill -9 $node_pid $router_pid; wait $node_pid $router_pid 2>/dev/null || true; rm -rf "$log"' EXIT
for _ in $(seq 60); do
  grep -q ready "$log/node" && break
  sleep 0.5
done
sleep 2

cat <<EOF
# Liveliness tokens declared by rmw_zenoh_cpp $version on ROS 2 $distro, and what rclpy of the same
# installation reports of the nodes that declared them. Written by Scripts/graph-tokens/record.sh
# on $(date -u +%F); do not edit. The rows are described in Scripts/graph-tokens/observe.py.
EOF
env -u PYTHONPATH "${ZENOH_PYTHON:-python3}" "$here/tokens.py" "tcp/127.0.0.1:$port" 123
# rmw_zenoh_cpp may log on standard output, so only the rows are taken.
python3 "$here/observe.py" | grep -E $'^(node|pub|sub|srv|cli)\t'
