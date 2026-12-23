#!/usr/bin/env python3
"""Print what rclpy sees of the nodes of graph_node.py, as tab-separated fixture rows.

The calls are the ones behind `ros2 topic info -v`, `ros2 service list -t` and
`ros2 node info`. A row is one of

    node    name  namespace
    pub     topic  type  hash  reliability  durability  node  namespace
    sub     topic  type  hash  reliability  durability  node  namespace
    srv     service  type  node  namespace
    cli     service  type  node  namespace

with `-` for the hash where the distribution does not tell it (Humble).
"""

import time

import rclpy

NODES = [("graph_node", "/gt34"), ("helper", "/")]


def endpoint_row(kind, topic, info):
    type_hash = str(getattr(info, "topic_type_hash", "-"))
    qos = info.qos_profile
    return (
        kind, topic, info.topic_type, type_hash, qos.reliability.name, qos.durability.name,
        info.node_name, info.node_namespace)


def main():
    rclpy.init()
    observer = rclpy.create_node("observer")
    time.sleep(3)
    rows = [("node", name, namespace) for name, namespace in NODES]
    topics = observer.get_topic_names_and_types(no_demangle=False)
    for topic, _ in topics:
        for kind, infos in (
            ("pub", observer.get_publishers_info_by_topic(topic)),
            ("sub", observer.get_subscriptions_info_by_topic(topic)),
        ):
            rows += [endpoint_row(kind, topic, i) for i in infos if i.node_name != "observer"]
    for name, namespace in NODES:
        for kind, services in (
            ("srv", observer.get_service_names_and_types_by_node(name, namespace)),
            ("cli", observer.get_client_names_and_types_by_node(name, namespace)),
        ):
            rows += [(kind, s, t, name, namespace) for s, types in services for t in types]
    for row in sorted(rows):
        print("\t".join(row))
    rclpy.shutdown()


if __name__ == "__main__":
    main()
