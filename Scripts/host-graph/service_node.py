#!/usr/bin/env python3
"""A ROS 2 node whose services and action HostServiceTests calls, and that calls the
services and the action of HostServerTests.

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
- /hs/count_small  example_interfaces/srv/AddTwoInts  how many geometry_msgs/msg/Vector3 arrived on
                                                      /hs/small_best_effort (a = 0) or on
                                                      /hs/small_reliable (a = 1)

/hs/set_bool and, where rclpy can (from Kilted on), /hs/fibonacci have service introspection on:
what a client asks and gets is published on <service>/_service_event too.

HostServerTests serves /hs/swift/add, /hs/swift/echo and the action /hs/swift/fibonacci,
and has this node call them through services of its own, all of them
example_interfaces/srv/AddTwoInts. The sum is the outcome; NO_SERVER when the server did
not appear in 5 s, NO_ANSWER when it did not answer in 10 s, FAILED for another answer
than the one expected.

- /hs/call_add             the sum that /hs/swift/add gives for a and b, through a client
                           the node keeps
- /hs/call_add_new_client  the same through a client made for this call: its first call
- /hs/call_large           sends /hs/swift/echo (type_description_interfaces/srv/
                           GetTypeDescription, for its strings) a type name of a letters
                           and expects b letters back as the failure reason; the sum is the
                           number of letters that are the ones expected (not on Humble,
                           which has no such type)
- /hs/call_fibonacci       the last number of the goal of order a, when the goal succeeded
                           and gave feedback; with b = 1 the goal is cancelled after 0.3 s
                           and the sum is 1 when it ended cancelled
"""

import threading
import time
from array import array

import rclpy
from action_msgs.msg import GoalStatus
from rclpy.action import ActionClient, ActionServer, CancelResponse
from rclpy.callback_groups import ReentrantCallbackGroup
from rclpy.executors import MultiThreadedExecutor
from rclpy.node import Node
from rclpy.qos import QoSProfile, ReliabilityPolicy, qos_profile_system_default

from example_interfaces.action import Fibonacci
from example_interfaces.srv import AddTwoInts
from geometry_msgs.msg import Vector3
from nav_msgs.srv import GetMap, GetPlan, SetMap
from sensor_msgs.srv import SetCameraInfo
from std_srvs.srv import SetBool

try:
    from type_description_interfaces.srv import GetTypeDescription
except ImportError:  # Humble
    GetTypeDescription = None

try:
    from rclpy.service_introspection import ServiceIntrospectionState
except ImportError:  # Humble
    ServiceIntrospectionState = None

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


class SmallMessages:
    """Counts messages of a type of fixed size. A reader of Fast DDS makes room for exactly
    that size and refuses a sample with a larger payload."""

    def __init__(self, node, group):
        self.counts = [0, 0]
        topics = (("small_best_effort", ReliabilityPolicy.BEST_EFFORT), ("small_reliable", ReliabilityPolicy.RELIABLE))
        self.subscriptions = [
            node.create_subscription(
                Vector3, topic, lambda _, i=i: self.count(i), QoSProfile(depth=200, reliability=reliability))
            for i, (topic, reliability) in enumerate(topics)
        ]
        node.create_service(AddTwoInts, "count_small", self.answer, callback_group=group)

    def count(self, index):  # one callback at a time: the node's default callback group
        self.counts[index] += 1

    def answer(self, request, response):
        response.sum = self.counts[request.a]
        return response


NO_SERVER = -2
NO_ANSWER = -1
FAILED = -3


def letters(count):
    """The text HostServerTests and this node send each other: the alphabet, over and over."""
    alphabet = "abcdefghijklmnopqrstuvwxyz"
    return (alphabet * (count // 26 + 1))[:count]


def wait_for(future, timeout=10.0):
    """The result of a future that another thread of the executor completes, or None."""
    done = threading.Event()
    future.add_done_callback(lambda _: done.set())
    return future.result() if done.wait(timeout) else None


class Caller:
    """Calls the services and the action that HostServerTests serves."""

    def __init__(self, node, group):
        self.node = node
        self.group = group
        self.add = node.create_client(AddTwoInts, "/hs/swift/add", callback_group=group)
        self.fibonacci = ActionClient(node, Fibonacci, "/hs/swift/fibonacci", callback_group=group)
        callbacks = {
            "call_add": self.call_add,
            "call_add_new_client": self.call_add_new_client,
            "call_fibonacci": self.call_fibonacci,
        }
        if GetTypeDescription is not None:
            self.echo = node.create_client(GetTypeDescription, "/hs/swift/echo", callback_group=group)
            callbacks["call_large"] = self.call_large
        for name, callback in callbacks.items():
            node.create_service(AddTwoInts, name, callback, callback_group=group)

    def call(self, client, request):
        """The response, or NO_SERVER or NO_ANSWER."""
        if not client.wait_for_service(timeout_sec=5.0):
            return NO_SERVER
        answer = wait_for(client.call_async(request))
        return NO_ANSWER if answer is None else answer

    def call_add(self, request, response, client=None):
        answer = self.call(client or self.add, AddTwoInts.Request(a=request.a, b=request.b))
        response.sum = answer if isinstance(answer, int) else answer.sum
        return response

    def call_add_new_client(self, request, response):
        client = self.node.create_client(AddTwoInts, "/hs/swift/add", callback_group=self.group)
        try:
            return self.call_add(request, response, client)
        finally:
            self.node.destroy_client(client)

    def call_large(self, request, response):
        answer = self.call(self.echo, GetTypeDescription.Request(type_name=letters(request.a)))
        if isinstance(answer, int):
            response.sum = answer
        elif not answer.successful or len(answer.failure_reason) != request.b:
            response.sum = FAILED
        else:
            expected = letters(request.b)
            response.sum = sum(1 for got, want in zip(answer.failure_reason, expected) if got == want)
        return response

    def call_fibonacci(self, request, response):
        response.sum = self.run_goal(request.a, cancel=request.b == 1)
        return response

    def run_goal(self, order, cancel):
        if not self.fibonacci.wait_for_server(timeout_sec=5.0):
            return NO_SERVER
        feedback = []
        goal = wait_for(self.fibonacci.send_goal_async(
            Fibonacci.Goal(order=order), feedback_callback=lambda message: feedback.append(message.feedback)))
        if goal is None:
            return NO_ANSWER
        if not goal.accepted:
            return FAILED
        if cancel:
            time.sleep(0.3)
            if wait_for(goal.cancel_goal_async()) is None:
                return NO_ANSWER
        result = wait_for(goal.get_result_async(), timeout=20.0)
        if result is None:
            return NO_ANSWER
        if cancel:
            return int(result.status == GoalStatus.STATUS_CANCELED)
        if result.status != GoalStatus.STATUS_SUCCEEDED or not feedback:
            return FAILED
        return result.result.sequence[-1]


def introspect(node, server):
    """Publishes the server's calls with their contents, where this rclpy can."""
    if ServiceIntrospectionState is not None and hasattr(server, "configure_introspection"):
        server.configure_introspection(
            node.get_clock(), qos_profile_system_default, ServiceIntrospectionState.CONTENTS)


def main():
    rclpy.init()
    node = Node("service_node", namespace="/hs")
    group = ReentrantCallbackGroup()
    caller = Caller(node, group)  # noqa: F841 (kept alive with the node)
    small = SmallMessages(node, group)  # noqa: F841
    node.create_service(AddTwoInts, "add", add, callback_group=group)
    introspect(node, node.create_service(SetBool, "set_bool", set_bool, callback_group=group))
    node.create_service(GetPlan, "plan", plan, callback_group=group)
    node.create_service(SetCameraInfo, "camera_info", camera_info, callback_group=group)
    node.create_service(GetMap, "map", get_map, callback_group=group)
    node.create_service(SetMap, "set_map", set_map, callback_group=group)
    introspect(node, ActionServer(
        node, Fibonacci, "fibonacci", fibonacci, callback_group=group,
        cancel_callback=lambda _: CancelResponse.ACCEPT,
    ))
    executor = MultiThreadedExecutor(num_threads=16)
    executor.add_node(node)
    print("service node ready", flush=True)
    executor.spin()


if __name__ == "__main__":
    main()
