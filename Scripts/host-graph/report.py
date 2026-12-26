#!/usr/bin/env python3
"""Writes what the `ros2` command line says of a ROS domain as JSON, for HostGraphTests.

usage: report.py /ns/node [/ns/node ...]

The nodes are the ones to report; what other nodes (the command line's own, for example)
have in the graph is left out. The commands ask the ros2 daemon, whose graph fills up while
it discovers the nodes, so the report is written once two in a row are the same.

- `topics`: every topic the nodes publish, with type, its hash, node and QoS (`ros2 topic info -v`)
- `subscribedTopics`: the same for every topic they subscribe to
- `services`: every service the nodes serve, by node (`ros2 node info`), with the hash of its type
  from the installed definition, because that command says none
- `listedServices`: `ros2 service list`, which also has the names only a client asks for
- `actions`: every action with its servers and clients (`ros2 action list`, `… info`)
"""

import concurrent.futures
import functools
import json
import pathlib
import re
import subprocess
import sys
import time


def ros2(*arguments):
    done = subprocess.run(["ros2", *arguments], capture_output=True, text=True, timeout=60)
    if done.returncode != 0:
        raise RuntimeError(f"ros2 {' '.join(arguments)} failed:\n{done.stdout}{done.stderr}")
    return done.stdout.splitlines()


def name_and_type(line):
    """`/name [pkg/srv/Type]`, as the lists have it with -t."""
    name, types = re.fullmatch(r"(/\S*) \[(.*)\]", line.strip()).groups()
    return [(name, type_name) for type_name in types.split(", ")]


def node_section(lines, title):
    """The `/name: pkg/srv/Type` rows below one title of `ros2 node info`."""
    rows, inside = [], False
    for line in lines:
        if line.startswith("  ") and not line.startswith("    "):
            inside = line.strip() == f"{title}:"
        elif inside and line.startswith("    "):
            name, types = line.strip().split(": ")
            rows += [(name, type_name) for type_name in types.split(", ")]
    return rows


@functools.lru_cache(maxsize=None)
def installed_hash(type_name):
    """The hash of a service type, from the JSON that rosidl installs beside its definition."""
    package, kind, base = type_name.split("/")
    if kind == "action":
        base = re.sub("_(SendGoal|GetResult)$", "", base)
    prefix = ros2("pkg", "prefix", "--share", package)[0]
    description = json.loads((pathlib.Path(prefix) / kind / f"{base}.json").read_text())
    return next(row["hash_string"] for row in description["type_hashes"] if row["type_name"] == type_name)


def full_name(namespace, name):
    return f"{namespace.rstrip('/')}/{name}"


def endpoints(topic, nodes):
    """The publishers and the subscriptions of `topic` that `nodes` own, from `ros2 topic info -v`."""
    found, endpoint = [], {}
    for line in ros2("topic", "info", "-v", topic):
        key, _, value = line.strip().partition(": ")
        if key == "Node name":
            endpoint = {"name": value}
            found.append(endpoint)
        elif found:
            endpoint[key] = value
    rows = {"PUBLISHER": [], "SUBSCRIPTION": []}
    for endpoint in found:
        node = full_name(endpoint["Node namespace"], endpoint["name"])
        if node in nodes:
            rows[endpoint["Endpoint type"]].append(
                {
                    "topic": topic,
                    "type": endpoint["Topic type"],
                    "hash": endpoint["Topic type hash"],
                    "node": node,
                    "reliable": endpoint["Reliability"] == "RELIABLE",
                    "transientLocal": endpoint["Durability"] == "TRANSIENT_LOCAL",
                })
    return rows


def action(name, type_name, nodes):
    """The servers and clients of one action, from `ros2 action info`."""
    roles, role = {"servers": [], "clients": []}, None
    for line in ros2("action", "info", name):
        if line.startswith("Action servers"):
            role = "servers"
        elif line.startswith("Action clients"):
            role = "clients"
        elif role and line.strip() in nodes:
            roles[role].append(line.strip())
    return {"name": name, "type": type_name, **{key: sorted(value) for key, value in roles.items()}}


def read(nodes, pool):
    info = dict(zip(nodes, pool.map(lambda node: ros2("node", "info", "--include-hidden", node), nodes)))
    topics = sorted(
        {
            name
            for lines in info.values()
            for title in ("Publishers", "Subscribers")
            for name, _ in node_section(lines, title)
        })
    services = sorted(
        (name, type_name, node)
        for node, lines in info.items()
        for name, type_name in node_section(lines, "Service Servers"))
    listed = pool.submit(ros2, "service", "list", "-t", "--include-hidden-services")
    actions = [pair for line in ros2("action", "list", "-t") for pair in name_and_type(line)]
    found = list(pool.map(lambda topic: endpoints(topic, nodes), topics))

    def rows(kind):
        return sorted((row for rows in found for row in rows[kind]), key=lambda row: (row["topic"], row["node"]))

    return {
        "nodes": nodes,
        "topics": rows("PUBLISHER"),
        "subscribedTopics": rows("SUBSCRIPTION"),
        "services": [
            {"name": name, "type": type_name, "hash": installed_hash(type_name), "node": node}
            for name, type_name, node in services
        ],
        "listedServices": [
            {"name": name, "type": type_name} for line in listed.result() for name, type_name in name_and_type(line)
        ],
        "actions": list(pool.map(lambda pair: action(*pair, nodes), actions)),
    }


def main():
    nodes = sys.argv[1:]
    report, last, problem = None, None, None
    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        for _ in range(20):
            try:
                report = read(nodes, pool)
            except RuntimeError as error:
                # The daemon does not know a node or a topic yet.
                report, problem = None, error
            if report is not None and report == last:
                json.dump(report, sys.stdout, indent=1)
                print()
                return
            last = report
            time.sleep(1)
    sys.exit(f"the graph did not settle: {problem}")


if __name__ == "__main__":
    main()
