#!/bin/bash
# Run the ROS 2 nodes of graph-tokens/graph_node.py on this host, write down what the `ros2`
# command line says of them, and run a command (the tests that compare it with
# ROS2Context.graph(), or that subscribe to the nodes) beside them.
#
# usage: check.sh <rmw> <command...>
#   check.sh rmw_zenoh_cpp swift test --filter HostGraphTests
#   check.sh rmw_zenoh_cpp swift test --filter HostSubscriptionTests
#
# Run it in a shell where a ROS 2 distribution is set up, with the RMW, ros2cli's node, topic,
# service and action commands, tf2_msgs, std_srvs, sensor_msgs and nav_msgs installed. The
# command gets, in its environment:
#   ROS2_HOST_REPORT         the JSON file report.py wrote
#   ROS2_HOST_LOCATOR        the locator of rmw_zenohd; empty with a DDS RMW
#   ROS2_HOST_DISTRO         the nodes' distribution
#   ROS2_HOST_RMW            the nodes' RMW
#   ROS2_HOST_DOMAIN_ID      the nodes' domain
#   ROS2_HOST_NODE_PID       the process of the nodes, for a test that ends it
#   ROS2_HOST_NODE_LOG       what the nodes print, the RMW's warnings among it
#   ROS2_HOST_LATCHED_BYTES  the data bytes of the PointCloud2 latched on /gt34/cloud_map
# With ROS2_HOST_SERVICES=1 the node of service_node.py runs too (example_interfaces needed),
# for HostServiceTests, and the command also gets:
#   ROS2_HOST_SERVICES_LOG   what that node prints
# The tests can also run on another machine than the nodes, with these variables copied to it
# and ROS2_HOST_DDS_PEERS set to the addresses of this host (DDS without multicast).
set -eo pipefail

rmw=${1:?usage: check.sh <rmw> <command...>}
shift
here=$(cd "$(dirname "$0")" && pwd)
port=${PORT:-7547}
work=$(mktemp -d)
pids=()
# SIGKILL: some versions of the router and of rclpy do not end on SIGTERM.
cleanup() {
  ros2 daemon stop > /dev/null 2>&1 || true
  [ ${#pids[@]} -eq 0 ] || { kill -9 "${pids[@]}" 2> /dev/null; wait "${pids[@]}" 2> /dev/null; } || true
  rm -rf "$work"
}
trap cleanup EXIT

export RMW_IMPLEMENTATION=$rmw ROS_DOMAIN_ID=${ROS2_HOST_DOMAIN_ID:-79}
export ROS2_HOST_RMW=$rmw ROS2_HOST_DOMAIN_ID=$ROS_DOMAIN_ID ROS2_HOST_LOCATOR='' ROS2_HOST_REPORT=$work/report.json
# apt's setup.bash sets ROS_DISTRO only with the ros_environment package, which ros-base brings.
export ROS2_HOST_DISTRO=${ROS_DISTRO:?set it to the distribution, for example jazzy} ROS2_HOST_LATCHED_BYTES=${ROS2_HOST_LATCHED_BYTES:-20000000}
if [ "$rmw" = rmw_zenoh_cpp ]; then
  router=$(ros2 pkg prefix rmw_zenoh_cpp)/lib/rmw_zenoh_cpp/rmw_zenohd
  ZENOH_CONFIG_OVERRIDE="listen/endpoints=[\"tcp/127.0.0.1:$port\"]" "$router" > "$work/router" 2>&1 &
  pids+=($!)
  export ROS2_HOST_LOCATOR=tcp/127.0.0.1:$port
  export ZENOH_CONFIG_OVERRIDE="connect/endpoints=[\"$ROS2_HOST_LOCATOR\"]"
  for _ in $(seq 40); do
    (: > "/dev/tcp/127.0.0.1/$port") 2> /dev/null && break
    sleep 0.5
  done
fi

python3 "$here/../graph-tokens/graph_node.py" --latched-bytes "$ROS2_HOST_LATCHED_BYTES" > "$work/node" 2>&1 &
export ROS2_HOST_NODE_PID=$! ROS2_HOST_NODE_LOG=$work/node
pids+=("$ROS2_HOST_NODE_PID")
reported=(/gt34/graph_node /helper)
# The services and the action HostServiceTests calls; without them the graph is the one
# HostGraphTests expects.
if [ "${ROS2_HOST_SERVICES:-}" = 1 ]; then
  python3 "$here/service_node.py" > "$work/services" 2>&1 &
  pids+=($!)
  export ROS2_HOST_SERVICES_LOG=$work/services
  reported+=(/hs/service_node)
fi

# A daemon of an earlier run would answer with what it still remembers.
ros2 daemon stop > /dev/null
# While the port of a daemon that just ended is not free, `start` says that one is running already.
for _ in $(seq 70); do
  ros2 daemon start > /dev/null
  [[ $(ros2 daemon status) == *"is running"* ]] && break
  sleep 1
done
python3 "$here/report.py" "${reported[@]}" > "$ROS2_HOST_REPORT" || {
  echo "::error::no report of the ROS 2 nodes over $rmw"
  tail -n 50 "$work"/node "$work"/router 2> /dev/null || true
  exit 1
}
echo "host graph over $rmw: $(grep -c '"node"' "$ROS2_HOST_REPORT") endpoints"

# The nodes' own settings must not reach the RCL backend of the tests.
env -u ZENOH_CONFIG_OVERRIDE -u RMW_IMPLEMENTATION -u ROS_DOMAIN_ID "$@"
