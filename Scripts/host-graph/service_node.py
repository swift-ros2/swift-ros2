#!/usr/bin/env python3
"""A ROS 2 node whose services and action HostServiceTests calls.

Started by check.sh when ROS2_HOST_SERVICES=1. The services are chosen for what a request
in the wrong mapping does to a server (see DDSRequestMapping): requests of a fixed size,
requests that start with a string or a sequence, and data too large for one packet in
either direction. The executor runs callbacks in parallel, so the answers of a burst of
calls come back in another order than the requests went out.

- /hs/add          example_interfaces/srv/AddTwoInts  the sum, after (a % 7) * 20 ms, or after
                                                      1.5 s when b is negative
- /hs/set_bool     std_srvs/srv/SetBool               success = data, message "on" or "off"
- /hs/plan         nav_msgs/srv/GetPlan               a path of the start and the goal
- /hs/camera_info  sensor_msgs/srv/SetCameraInfo      success when the fields are the ones sent
- /hs/map          nav_msgs/srv/GetMap                a grid of 1000 x 1000 cells (1 MB)
- /hs/set_map      nav_msgs/srv/SetMap                success when every cell is the one sent
- /hs/fibonacci    example_interfaces/action/Fibonacci  one number every 50 ms, can be cancelled
"""

import time
from array import array

import rclpy
from rclpy.action import ActionServer, CancelResponse
from rclpy.callback_groups import ReentrantCallbackGroup
from rclpy.executors import MultiThreadedExecutor
from rclpy.node import Node

from example_interfaces.action import Fibonacci
from example_interfaces.srv import AddTwoInts
from nav_msgs.srv import GetMap, GetPlan, SetMap
from sensor_msgs.srv import SetCameraInfo
from std_srvs.srv import SetBool

MAP_SIDE = 1000


def cell(index):
    return index % 100


def add(request, response):
    time.sleep(1.5 if request.b < 0 else (request.a % 7) * 0.02)
    response.sum = request.a + request.b
    return response


def set_bool(request, response):
    response.success = request.data
    response.message = "on" if request.data else "off"
    return response


def plan(request, response):
    response.plan.header.frame_id = request.start.header.frame_id
    response.plan.poses = [request.start, request.goal]
    return response


def camera_info(request, response):
    info = request.camera_info
    response.success = (
        info.header.frame_id == "camera"
        and (info.height, info.width) == (480, 640)
        and info.distortion_model == "plumb_bob"
        and list(info.d) == [0.5, -0.25]
        and info.k[4] == 2.5
        and info.roi.width == 320
    )
    response.status_message = info.distortion_model
    return response


def get_map(_, response):
    response.map.header.frame_id = "map"
    response.map.info.resolution = 0.05
    response.map.info.width = response.map.info.height = MAP_SIDE
    response.map.data = array("b", (cell(i) for i in range(MAP_SIDE * MAP_SIDE)))
    return response


def set_map(request, response):
    grid = request.map
    response.success = (
        len(grid.data) == grid.info.width * grid.info.height
        and all(value == cell(i) for i, value in enumerate(grid.data))
        and request.initial_pose.header.frame_id == "map"
    )
    return response


def fibonacci(goal):
    sequence = [0, 1]
    for _ in range(1, goal.request.order):
        if goal.is_cancel_requested:
            goal.canceled()
            return Fibonacci.Result(sequence=sequence)
        sequence.append(sequence[-1] + sequence[-2])
        goal.publish_feedback(Fibonacci.Feedback(sequence=sequence))
        time.sleep(0.05)
    goal.succeed()
    return Fibonacci.Result(sequence=sequence)


def main():
    rclpy.init()
    node = Node("service_node", namespace="/hs")
    group = ReentrantCallbackGroup()
    node.create_service(AddTwoInts, "add", add, callback_group=group)
    node.create_service(SetBool, "set_bool", set_bool, callback_group=group)
    node.create_service(GetPlan, "plan", plan, callback_group=group)
    node.create_service(SetCameraInfo, "camera_info", camera_info, callback_group=group)
    node.create_service(GetMap, "map", get_map, callback_group=group)
    node.create_service(SetMap, "set_map", set_map, callback_group=group)
    ActionServer(
        node, Fibonacci, "fibonacci", fibonacci, callback_group=group,
        cancel_callback=lambda _: CancelResponse.ACCEPT,
    )
    executor = MultiThreadedExecutor(num_threads=8)
    executor.add_node(node)
    print("service node ready", flush=True)
    executor.spin()


if __name__ == "__main__":
    main()
