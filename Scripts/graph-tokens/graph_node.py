#!/usr/bin/env python3
"""ROS 2 nodes with one endpoint of every kind the graph announces.

Run it with the RMW whose graph is wanted, for example
`RMW_IMPLEMENTATION=rmw_zenoh_cpp ROS_DOMAIN_ID=123 python3 graph_node.py`.
`record.sh` records the liveliness tokens of these nodes as test fixtures.

`/gt34/graph_node` has publishers, subscriptions, a service server, a service client, an
action server and an action client. `/helper`, in the root namespace, serves the same
`/gt34/reset` as `/gt34/graph_node` and a service of its own. The action is
`tf2_msgs/action/LookupTransform`, because every ros-base installation has it.

`--latched-bytes N` adds what the tests that subscribe to a real host need; `record.sh` does not
ask for it. `/gt34/cloud_map` latches one `PointCloud2` with N bytes of data. `/gt34/image` and
`/gt34/footprint` are published five times a second, and so is `/gt34/subscribers`: what this
host knows of the subscriptions of those three, as `ros2 topic info -v` says it, in JSON.
"""

import argparse
import json
from array import array

import rclpy
from rclpy.action import ActionClient, ActionServer
from rclpy.executors import SingleThreadedExecutor
from rclpy.node import Node
from rclpy.qos import DurabilityPolicy, QoSProfile, ReliabilityPolicy

from geometry_msgs.msg import Point32, PolygonStamped, PoseWithCovarianceStamped
from nav_msgs.msg import OccupancyGrid
from sensor_msgs.msg import Image, LaserScan, PointCloud2
from std_msgs.msg import String
from std_srvs.srv import Empty, Trigger
from tf2_msgs.action import LookupTransform

RELIABLE = QoSProfile(depth=7)
LATCHED = QoSProfile(depth=1, durability=DurabilityPolicy.TRANSIENT_LOCAL)
BEST_EFFORT = QoSProfile(depth=5, reliability=ReliabilityPolicy.BEST_EFFORT)


def publish_for_subscribers(node):
    """The live topics and the report of who subscribes to them."""
    image = Image(height=100, width=100, encoding="rgb8", step=300, data=array("B", bytes(30000)))
    image.header.frame_id = "camera"
    footprint = PolygonStamped()
    footprint.header.frame_id = "base_link"
    footprint.polygon.points = [Point32(x=0.5, y=0.25, z=0.0)]
    images = node.create_publisher(Image, "image", BEST_EFFORT)
    footprints = node.create_publisher(PolygonStamped, "footprint", RELIABLE)
    subscribers = node.create_publisher(String, "subscribers", RELIABLE)

    def publish():
        images.publish(image)
        footprints.publish(footprint)
        report = [
            {
                "topic": topic,
                "type": info.topic_type,
                "node": f"{info.node_namespace.rstrip('/')}/{info.node_name}",
                "reliable": info.qos_profile.reliability == ReliabilityPolicy.RELIABLE,
                "transientLocal": info.qos_profile.durability == DurabilityPolicy.TRANSIENT_LOCAL,
            }
            for topic in ("/gt34/cloud_map", "/gt34/image", "/gt34/footprint")
            for info in node.get_subscriptions_info_by_topic(topic)
        ]
        subscribers.publish(String(data=json.dumps(report)))

    node.create_timer(0.2, publish)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--latched-bytes", type=int, default=0)
    latched_bytes = parser.parse_args().latched_bytes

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

    if latched_bytes > 0:
        # 0 to 250 over and over: 251 is prime, so a lost or repeated piece changes the bytes.
        data = array("B", (bytes(range(251)) * (latched_bytes // 251 + 1))[:latched_bytes])
        cloud = PointCloud2(height=1, width=latched_bytes, point_step=1, row_step=latched_bytes, data=data)
        node.create_publisher(PointCloud2, "cloud_map", LATCHED).publish(cloud)
        publish_for_subscribers(node)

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
