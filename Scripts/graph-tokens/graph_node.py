#!/usr/bin/env python3
"""ROS 2 nodes with one endpoint of every kind the graph announces.

Run it with the RMW whose graph is wanted, for example
`RMW_IMPLEMENTATION=rmw_zenoh_cpp ROS_DOMAIN_ID=123 python3 graph_node.py`.
`record.sh` records the liveliness tokens of these nodes as test fixtures.

`/gt34/graph_node` has publishers, subscriptions, a service server, a service client, an
action server and an action client. `/helper`, in the root namespace, serves the same
`/gt34/reset` as `/gt34/graph_node` and a service of its own. The action is
`tf2_msgs/action/LookupTransform`, because every ros-base installation has it.
"""

import rclpy
from rclpy.action import ActionClient, ActionServer
from rclpy.executors import SingleThreadedExecutor
from rclpy.node import Node
from rclpy.qos import DurabilityPolicy, QoSProfile, ReliabilityPolicy

from geometry_msgs.msg import PoseWithCovarianceStamped
from nav_msgs.msg import OccupancyGrid
from sensor_msgs.msg import LaserScan, PointCloud2
from std_msgs.msg import String
from std_srvs.srv import Empty, Trigger
from tf2_msgs.action import LookupTransform

RELIABLE = QoSProfile(depth=7)
LATCHED = QoSProfile(depth=1, durability=DurabilityPolicy.TRANSIENT_LOCAL)
BEST_EFFORT = QoSProfile(depth=5, reliability=ReliabilityPolicy.BEST_EFFORT)


def main():
    rclpy.init()
    node = Node("graph_node", namespace="/gt34")
    node.create_publisher(String, "chatter", RELIABLE)
    node.create_publisher(OccupancyGrid, "map", LATCHED)
    node.create_publisher(LaserScan, "scan", BEST_EFFORT)
    node.create_publisher(PointCloud2, "points", BEST_EFFORT)
    node.create_subscription(PoseWithCovarianceStamped, "/initialpose", lambda _: None, RELIABLE)
    node.create_subscription(OccupancyGrid, "floor", lambda _: None, LATCHED)
    node.create_subscription(PointCloud2, "cloud_in", lambda _: None, BEST_EFFORT)
    node.create_service(Trigger, "reset", lambda _, response: response)
    node.create_client(Empty, "clear")
    ActionServer(node, LookupTransform, "lookup", lambda _: LookupTransform.Result())
    ActionClient(node, LookupTransform, "other_lookup")

    helper = Node("helper")
    helper.create_service(Trigger, "/gt34/reset", lambda _, response: response)
    helper.create_service(Empty, "clear_all", lambda _, response: response)

    executor = SingleThreadedExecutor()
    executor.add_node(node)
    executor.add_node(helper)
    print("ready", flush=True)
    try:
        executor.spin()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
