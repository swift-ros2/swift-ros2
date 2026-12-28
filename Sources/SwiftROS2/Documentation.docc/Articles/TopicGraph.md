# Discovering Topics and Services

List the published topics of a ROS domain, with each publisher's QoS and node, and its
services, with the nodes that serve them.

## Overview

``ROS2Context/topicGraph()`` returns a snapshot of every topic in the context's ROS
domain that has at least one known publisher, the information `ros2 topic list -t` and
`ros2 topic info -v` show. It works on wire Zenoh, wire DDS and RCL, and needs no node.

Each ``TopicInfo`` is one topic name and one type. A topic published with two types
appears twice, with the same ``TopicInfo/name``. Its ``TopicInfo/publishers`` hold one
``EndpointQoS`` per publisher: reliability, durability, node name, node namespace and
type hash. The result is sorted by name and then type; the publishers by node namespace,
node name, reliability (reliable first), durability (volatile first) and type hash.

```swift
import SwiftROS2

let context = try await ROS2Context(
    transport: .zenoh(locator: "tcp/192.168.1.10:7447"), domainId: 123)
for topic in try await context.topicGraph() {
    print(topic.name, topic.typeName)
    for publisher in topic.publishers {
        print("  \(publisher.nodeNamespace) \(publisher.nodeName)",
              publisher.reliability, publisher.durability)
    }
}
```

Names are absolute (`/kachaka/mapping/map`), types are in ROS form
(`nav_msgs/msg/OccupancyGrid`, the same string as `typeInfo.typeName` of the generated
Swift type), and node namespaces are absolute, `/` for the root namespace.

## What the snapshot contains

- **Hidden topics.** The `/<action>/_action/feedback` and `/<action>/_action/status`
  topics of action servers are listed. The DDS topics that carry services are not.
- **Your own publishers.** The context's own publishers, and those of other contexts
  in the process, are listed. Drop them by node name and namespace (see below).
- **Unknown nodes.** A publisher whose node the transport cannot attribute is listed
  with `_NODE_NAME_UNKNOWN_` and `_NODE_NAMESPACE_UNKNOWN_`, as `ros2 topic info -v`
  does, never dropped. On wire DDS this is a writer whose node's `ros_discovery_info`
  record has not arrived yet, or a writer of a non-ROS participant.
- **Conservative QoS.** A reliability the transport cannot read as RELIABLE is reported
  as ``QoSProfile/Reliability/bestEffort``, and a durability it cannot read as
  TRANSIENT_LOCAL (or, on wire DDS, TRANSIENT or PERSISTENT) as
  ``QoSProfile/Durability/volatile``.

## Services

``ROS2Context/graph()`` returns the topics, the subscribed topics and the services of one
moment. Its ``ROS2Graph/topics`` are what ``ROS2Context/topicGraph()`` returns; its
``ROS2Graph/services`` hold one ``ServiceInfo`` per service name and type, with the nodes
that serve it:

```swift
let graph = try await context.graph()
for service in graph.services where service.typeName == "std_srvs/srv/Trigger" {
    for server in service.servers {
        print(service.name, "served by", server.nodeNamespace, server.nodeName)
    }
}
```

- **Only services with a server.** `ros2 service list` also shows the names that only a
  client asks for; the graph leaves them out, so ``ServiceInfo/servers`` is never empty.
- **Hidden services.** A node's parameter services (`/<node>/get_parameters`) and an
  action's (`/<action>/_action/send_goal`, `…/get_result`, `…/cancel_goal`) are listed.
- **Two nodes, one name.** Both are in ``ServiceInfo/servers``. A call reaches one of them,
  and which one is not defined.
- **No QoS.** Services are reliable, and a client does not choose its QoS from the server's.
- **Actions.** A node that publishes `/<action>/_action/feedback` with a type that ends in
  `_FeedbackMessage` is a server of that action, the rule `ros2 action list` uses.

## Subscriptions

``ROS2Graph/subscribedTopics`` hold one ``SubscribedTopicInfo`` per topic name and type that
something subscribes to, whether or not anything publishes it. They tell an app where a
robot listens, for example which topic takes an initial pose:

```swift
let graph = try await context.graph()
let poses = graph.subscribedTopics.filter {
    $0.typeName == "geometry_msgs/msg/PoseWithCovarianceStamped"
}
for topic in poses {
    print(topic.name, "is read by", topic.subscribers.map(\.nodeName))
}
```

- **Your own subscriptions.** They are listed, as your own publishers are.
- **Conservative QoS.** An ``EndpointQoS`` of a subscription is what it asks for. A
  reliability the transport cannot read is reported as
  ``QoSProfile/Reliability/reliable``, the other way round than for a publisher: a
  publisher that offers more than a subscription asks for still reaches it.
- **Publishing to it.** Offer at least what every subscription asks for: reliable when one
  of them is reliable, transient-local when one of them is transient-local.
- **Action clients.** A node that subscribes to `/<action>/_action/feedback` is a client of
  that action.

## Type hashes

``EndpointQoS/typeHash`` is the hash of the message type as the endpoint's node has it, and
``ServiceInfo/Server/typeHash`` that of the service type: `RIHS01_` and 64 hexadecimal
digits, computed from the definition of the type and of every type in it. Two endpoints
with one type name and different hashes have different versions of the type. A Swift type
has its own in `typeInfo.typeHash` or `typeInfo.serviceTypeHash`.

A hash is `nil` when the node does not announce it, or when the transport does not read it:

| | Wire Zenoh | Wire DDS | RCL |
|---|---|---|---|
| Topics | Jazzy and later | Jazzy and later | Jazzy and later |
| Services | Jazzy and later | Lyrical and later | never |

Over DDS a node on Jazzy or Kilted announces the hashes of a service's request and response
only, and the hash of the service cannot be computed from those two.

## Asking what a type is

A node tells the definition of the types it uses to whoever has their hashes, so an app can
read a topic, or call a service, whose type it was not built with:

```swift
let graph = try await context.graph()
guard
    let topic = graph.topics.first(where: { $0.name == "/dock/state" }),
    let publisher = topic.publishers.first(where: { $0.typeHash != nil }),
    let typeHash = publisher.typeHash
else { return }
let answer = try await node.typeDescription(
    of: topic.typeName, typeHash: typeHash,
    fromNode: publisher.nodeName, namespace: publisher.nodeNamespace)
```

`DynamicMessageType` of the `SwiftROS2Dynamic` product of swift-ros2-rosidl is made from the
answer. It reads the messages of a ``ROS2RawSubscription`` and writes the requests of a
``ROS2RawClient``. Nodes answer from Jazzy on. On wire DDS a node on `rmw_cyclonedds_cpp`
or on `rmw_fastrtps_cpp` can be asked, as with every service, and on RCL none can.

## Polling both graphs

An app that polls more than the published topics polls ``ROS2Context/graph()`` alone: a
second poll of ``ROS2Context/topicGraph()`` tells it nothing more. On wire Zenoh the router answers
``ROS2Context/graph()`` with the tokens of every endpoint and node of the domain, and
``ROS2Context/topicGraph()`` with those of the publishers only, so an app that needs the
topics alone keeps the latter. What follows holds for both.

## Choosing a subscriber QoS

A subscription matches a DDS publisher only when it asks for no more than the publisher
offers: a reliable reader does not match a best-effort writer, and a transient-local
reader does not match a volatile one. To subscribe to a topic you did not publish, ask
for reliable only when every publisher is reliable, and for transient-local only when
every publisher is transient-local. The conservative mapping above keeps this rule
safe: a value the transport could not read can only lower the result, and a lowered
reader still matches every writer.

```swift
let ownNamespace = "/viewer"
let graph = try await context.topicGraph()
guard
    let map = graph.first(where: { $0.name == "/map" && $0.typeName == "nav_msgs/msg/OccupancyGrid" })
else { return }

// Drop this app's own publishers; the graph lists them too.
let publishers = map.publishers.filter { $0.nodeNamespace != ownNamespace }
guard !publishers.isEmpty else { return }

let qos = QoSProfile(
    reliability: publishers.allSatisfy { $0.reliability == .reliable } ? .reliable : .bestEffort,
    durability: publishers.allSatisfy { $0.durability == .transientLocal } ? .transientLocal : .volatile,
    history: .keepLast(1))
let subscription = try await node.createSubscription(
    OccupancyGrid.self, topic: map.name, qos: qos, delivery: .latestOnly
) { grid in
    show(grid)
}
```

The graph cannot list a publisher that has not been discovered yet. If it lists only a
transient-local publisher and a volatile one appears later, a transient-local DDS reader
does not match the newcomer. Poll the graph and re-resolve the QoS when the set of
publishers changes.

## Freshness per transport

| | Wire Zenoh | Wire DDS | RCL |
|---|---|---|---|
| Source | the router, asked for the endpoints' liveliness tokens on every call | CycloneDDS discovery (`DCPSPublication`) and `ros_discovery_info`, read locally | rmw's graph cache, read locally |
| A remote publisher that went away | gone on the next call | listed until its participant's lease expires | on `rmw_cyclonedds_cpp`, listed until the lease expires; on `rmw_zenoh_cpp`, gone when its token is withdrawn |
| Right after the context opens | complete once the router answers | partial until discovery settles | partial until discovery settles |
| Humble hosts | yes | yes | no |

Discovery on wire DDS and RCL is asynchronous. For the first seconds after a context
opens, the result can miss remote publishers, and on wire DDS a listed publisher can
carry `_NODE_NAME_UNKNOWN_` until its node's record arrives. Do not read an early empty
or partial result as "nothing is published".

On RCL the graph is read through an internal node, `_swift_ros2_graph` in `/`, which
the first call creates and ``ROS2Context/shutdown()`` destroys. The leading underscore
hides it from `ros2 node list` unless `-a` is passed.

## Polling and errors

The call does not observe task cancellation, and it never runs a blocking read on the
Swift concurrency cooperative pool: on wire Zenoh it waits for the router's answer for
at most 1.5 s, and on wire DDS and RCL the cache is read on a serial dispatch queue
owned by the session. A poll every few seconds is enough for most uses.

- ``TransportError/notConnected`` — the context is shut down, or the wire Zenoh session
  has lost its router. Not recoverable: create a new context.
- ``TransportError/sessionUnhealthy(_:)`` — recoverable. On wire Zenoh, the router did
  not answer within 1.5 s or the query failed; the call never returns a partial list.
  On wire DDS and RCL, the discovery cache could not be read.
- ``TransportError/unsupportedFeature(_:)`` — the transport has no graph support.

Treat `.sessionUnhealthy` as a missed poll: keep the last graph and try again.

zenoh-pico does not time out a liveliness query the router never finishes. A wire Zenoh
call made while such a query is still pending, for up to 10 s, throws
`.sessionUnhealthy` at once and starts nothing; after that the query is abandoned and the
next call starts a new one. ``ROS2Context/graph()`` and ``ROS2Context/topicGraph()`` count
separately. When three abandoned queries of one of them are pending, the session is
graph-stalled: that call throws `.sessionUnhealthy` at once and
``ROS2Context/isConnected`` is `false` until the context is rebuilt, while publishers
and subscriptions keep working. A watchdog that rebuilds the context when
`isConnected` turns false therefore also recovers a stalled graph.
