# swift-ros2

[![Apple CI](https://img.shields.io/github/actions/workflow/status/swift-ros2/swift-ros2/ci.yml?branch=main&label=Apple)](https://github.com/swift-ros2/swift-ros2/actions/workflows/ci.yml)
[![Linux CI](https://img.shields.io/github/actions/workflow/status/swift-ros2/swift-ros2/ci.yml?branch=main&label=Linux)](https://github.com/swift-ros2/swift-ros2/actions/workflows/ci.yml)
[![Windows CI](https://img.shields.io/github/actions/workflow/status/swift-ros2/swift-ros2/ci.yml?branch=main&label=Windows)](https://github.com/swift-ros2/swift-ros2/actions/workflows/ci.yml)
[![Android CI](https://img.shields.io/github/actions/workflow/status/swift-ros2/swift-ros2/ci.yml?branch=main&label=Android)](https://github.com/swift-ros2/swift-ros2/actions/workflows/ci.yml)
[![Latest release](https://img.shields.io/github/v/release/swift-ros2/swift-ros2?label=release&sort=semver)](https://github.com/swift-ros2/swift-ros2/releases)
[![ROS 2](https://img.shields.io/badge/ROS%202-Humble%20%7C%20Jazzy%20%7C%20Kilted%20%7C%20Lyrical%20%7C%20Rolling-22314E.svg)](https://docs.ros.org)
[![License](https://img.shields.io/badge/license-Apache%202.0-blue.svg)](LICENSE)
[![SPI Swift compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fswift-ros2%2Fswift-ros2%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/swift-ros2/swift-ros2)
[![SPI platform compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fswift-ros2%2Fswift-ros2%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/swift-ros2/swift-ros2)

Native Swift client library for ROS 2. Publish and subscribe to ROS 2 topics over **Zenoh** or **DDS** on every consumer device OS that runs Swift — no `rcl` cross-compile for you, no bridge. A single `.package(url:)` on Apple, `apt install ros-<distro>-cyclonedds` on Linux, a vanilla `swift build` on Windows / Android. The API is Swift-native (`async`/`await`, `AsyncStream`, `Sendable`) and round-trip compatible with `rmw_zenoh_cpp` / `rmw_cyclonedds_cpp`.

Shipping on the SemVer-stable **3.x** line (latest tag in the release badge). 3.0 split the project into three packages; see [Packages](#packages) and [`MIGRATION.md`](MIGRATION.md). Extracted from [Conduit, powered by ROS](https://apps.apple.com/app/apple-store/id6757171237?pt=1392401&ct=conduit-direct&mt=8) — downloaded over **10,000** times and a former **#4** in the App Store's Developer Tools category.

## Quick Start

```swift
import SwiftROS2
import CommonInterfaces   // standard messages (sensor_msgs, std_msgs, …) from swift-ros2-common-interfaces

// Publish an IMU message over Zenoh. The ROS 2 domain is part of every Zenoh key
// expression and defaults to 0: pass `domainId:` to match the host's ROS_DOMAIN_ID.
let context = try await ROS2Context(
    transport: .zenoh(locator: "tcp/192.168.1.100:7447"), distro: .jazzy,
    domainId: 123)
let node = try await context.createNode(name: "sensor_node", namespace: "/ios")
let pub = try await node.createPublisher(Imu.self, topic: "imu")
try pub.publish(Imu(
    header: Header.now(frameId: "imu_link"),
    linearAcceleration: Vector3(x: 0, y: 0, z: 9.81)))

// Same over DDS — identical Node / Publisher / Subscription API from here on.
let ddsContext = try await ROS2Context(transport: .ddsMulticast(domainId: 123))

// Subscribe.
let sub = try await node.createSubscription(Imu.self, topic: "imu")
for await msg in sub.messages { print("accel: \(msg.linearAcceleration)") }
```

A Zenoh publisher and a `ros2` subscriber only see each other when their domains agree, because the domain is the first segment of the key expression (`<domain>/<namespace>/<topic>/…`). The default is `0`; when the host runs with `ROS_DOMAIN_ID=123`, a context left on domain 0 publishes without any error and the host receives nothing. `ROS2Context(transport:distro:domainId:)` is the way to set the domain; `domainId` takes precedence over the domain carried by the `TransportConfig` (`.zenoh(locator:domainId:)`, `.ddsMulticast(domainId:)`, …).

`distro` names the host's ROS 2 distribution (default `.jazzy`) and is what a context uses for the wire format unless the transport says otherwise. `TransportConfig.wireMode` (`.zenoh(locator:wireMode:)`) is that override: an explicit `wireMode` takes precedence over `distro` for the wire format of the session (the Zenoh key expressions and tokens, and the layout of the wire DDS `ros_discovery_info` record), while `distro` keeps deciding the type hash and schema handling of the entities. Pass the host's distribution as `distro` and leave `wireMode` unset; the context logs a warning when the two differ.

### Services

`ROS2Service<S>` / `ROS2Client<S>` round-trip a typed request / response over either transport (Zenoh queryables or DDS rq/rr topics). Failures surface as `ServiceError` (`.timeout`, `.handlerFailed`, `.serviceUnavailable`, `.taskCancelled`, …).

```swift
// `TriggerSrv` is std_srvs/srv/Trigger from the `StdSrvs` module (re-exported by `CommonInterfaces`); any `ROS2ServiceType` works.
let svc = try await node.createService(TriggerSrv.self, name: "/trigger") { _ in
    TriggerSrv.Response(success: true, message: "ok")
}
let cli = try await node.createClient(TriggerSrv.self, name: "/trigger")
try await cli.waitForService(timeout: .seconds(5))
let resp = try await cli.call(.init(), timeout: .seconds(5))
```

`createRawClient` (3.5 and later) calls a service by the name of its type, for a type the app has no Swift code for: the request and the response are CDR bytes with their encapsulation header. On wire Zenoh, from Jazzy on, the request reaches a server only with the server's type hash, which [`graph()`](#graph) lists.

```swift
let start = try await node.createRawClient(
    name: "/dock/start", typeName: service.typeName, typeHash: service.servers[0].typeHash)
let response = try await start.call(request, timeout: .seconds(5))   // Data in, Data out
```

### Types an app has no code for

From Jazzy on, a node answers what the types of its topics and services are. `ROS2Node.typeDescription(of:typeHash:fromNode:namespace:timeout:)` (3.5 and later) asks it:

```swift
// With `topic` and `publisher` from `graph()`:
let answer = try await node.typeDescription(
    of: topic.typeName, typeHash: hash, fromNode: publisher.nodeName, namespace: publisher.nodeNamespace)
```

`DynamicMessageType(answer.typeDescription, sources: answer.typeSources)`, of the `SwiftROS2Dynamic` product of swift-ros2-rosidl, makes a type of the answer that reads what a raw subscription delivers and writes what a raw client sends. On wire DDS a node on `rmw_cyclonedds_cpp` or on `rmw_fastrtps_cpp` can be asked, as with every service. RCL cannot ask.

### Subscription delivery

A subscription delivers either every message or only the newest one (3.1 and later). `createSubscription(_:topic:qos:)` is unchanged and delivers every message: `messages` buffers the newest 100, and a handler set with `onMessage(_:)` runs on the transport's receive thread. For large messages or slow handlers (images, point clouds, maps), pass `delivery: .latestOnly`:

```swift
// `Image` is sensor_msgs/msg/Image from `SensorMsgs` (re-exported by `CommonInterfaces`).
let camera = try await node.createSubscription(
    Image.self, topic: "camera/image_raw", qos: .sensorData, delivery: .latestOnly
) { image in
    render(image)   // runs on the subscription's own serial queue
}
```

With `.latestOnly` the transport's receive thread only stores the raw payload in a one-message slot, replacing one that was not delivered yet, and returns. A serial queue owned by the subscription decodes the slot and calls the handler, so a slow handler never blocks the transport, the handler never runs concurrently with itself, and a replaced payload is never decoded. At most one payload waits and one message is being handled. The `messages` stream of such a subscription is finished at creation, and its reader keeps history `keepLast(1)`.

The `handler:` overload, with either delivery mode, attaches the handler before the transport subscriber exists, so nothing that arrives during creation is missed. That includes the cached samples a transient-local subscription gets from publishers that published before it joined:

- **Wire Zenoh** (since 3.0.0): a subscription with `durability: .transientLocal` queries the caches of the topic's transient-local publishers (rmw_zenoh_cpp's advanced publishers, and Swift ones) once, when it is created, and delivers the replies before the live samples that arrived meanwhile. The query waits at most 5 s, or as long as `SubscriptionOptions.historyTimeout` says, and up to 1000 live samples are held while it runs. A publisher that appears later is not queried; its later publishes reach the subscription directly. A volatile publisher has no cache, so the subscription gets its live samples only.
- **Wire DDS and RCL**: CycloneDDS and rmw replay the cached samples while the reader is created.

A latched message that is large for its network, a point cloud map over Wi-Fi for example, can take longer than those 5 s and is then lost. The overload that takes `options:` (3.4 and later) waits longer:

```swift
let map = try await node.createSubscription(
    PointCloud2.self, topic: "map/pointcloud", qos: .latched, delivery: .latestOnly,
    options: SubscriptionOptions(historyTimeout: .seconds(30))
) { cloud in
    show(cloud)
}
```

The query ends as soon as every cache has answered, so a longer time costs nothing while they do. If one never answers, the subscription delivers nothing until the time is over. The option has no effect on DDS and RCL, and none on a volatile subscription.

### Raw messages

`createRawSubscription` (3.4 and later) subscribes to a topic by the name of its type, for a type the app has no Swift code for: to measure the topic, to record it, or to decode later. Every message arrives as a `ROS2RawMessage`: its serialized bytes with their CDR header, and the time it was received.

```swift
let log = try await node.createRawSubscription(
    topic: "/behavior_tree_log", typeName: "nav2_msgs/msg/BehaviorTreeLog"
) { message in
    meter.add(bytes: message.size, at: message.receivedAt)   // on the transport's receive thread
}
```

The handler must not block: on wire Zenoh about 3 s can cost the session. There is no stream, no `.latestOnly` and no decoding here; `message.decode(as: Imu.self)` decodes on the caller's thread, with the schema of the context's distribution. Without a `typeHash:` the subscription takes every version of the type. On DDS a subscription that asks for more than a publisher offers gets nothing, silently, so take the QoS from [`graph()`](#graph). The names of the types come from there too, also for the topics beside services and actions: `/set_bool/_service_event` with `std_srvs/srv/SetBool_Event` where a node has service introspection on, and `/fibonacci/_action/feedback` with `example_interfaces/action/Fibonacci_FeedbackMessage`.

### Graph

`ROS2Context.graph()` (3.4 and later) returns a snapshot of the context's ROS domain: `topics`, the published topics that `topicGraph()` lists; `subscribedTopics`, every topic something subscribes to, with its ROS type and an `EndpointQoS` per subscription; and `services`, every service that has a server, with its ROS type and the nodes that serve it.

```swift
let graph = try await context.graph()
for service in graph.services where service.typeName == "std_srvs/srv/Trigger" {
    print(service.name, service.servers.map(\.nodeName))
}
for topic in graph.subscribedTopics where topic.typeName == "geometry_msgs/msg/PoseWithCovarianceStamped" {
    print(topic.name, "is read by", topic.subscribers.map(\.nodeName))
}
```

A topic is in `subscribedTopics` whether or not anything publishes it, so an app finds there where a robot listens (`/initialpose`, `/cmd_vel`). A reliability the transport cannot read is reported as `.reliable` for a subscription, because a publisher that offers more than it asks for still reaches it.

Hidden services are listed too: a node's parameter services and the three of an action (`/<action>/_action/send_goal` and its siblings). A name only a client asks for, which `ros2 service list` shows, is not. All lists come from one read, and what the next section says of `topicGraph()` (your own endpoints, unknown nodes, freshness, errors) holds for each of them. An app that polls more than the published topics polls `graph()` alone. On wire Zenoh the router answers with every endpoint of the domain, so an app that needs the topics only keeps `topicGraph()`, whose answer is smaller.

Every endpoint carries the hash of its type (3.5 and later): `EndpointQoS.typeHash` for a publisher or a subscription, `ServiceInfo.Server.typeHash` for the type of a service, the value that `ros2 topic info -v` prints as "Topic type hash". Two endpoints with one type name and different hashes have different versions of the type. It is `nil` where it is not known: on Humble, which has no type hashes, and for services over DDS before Lyrical and on RCL.

### Topic graph

`ROS2Context.topicGraph()` (3.1 and later) lists the published topics of the context's ROS domain, like `ros2 topic list -t` with the publishers of `ros2 topic info -v`. Each `TopicInfo` is one topic name and type, with an `EndpointQoS` per publisher: its reliability, durability, node name, node namespace and type hash.

```swift
for topic in try await context.topicGraph() {
    let latched = topic.publishers.allSatisfy { $0.durability == .transientLocal }
    print(topic.name, topic.typeName, topic.publishers.count, latched ? "latched" : "")
}
```

The result includes hidden topics (`/<action>/_action/feedback`, `/<action>/_action/status`) and the context's own publishers; drop your own by node name and namespace. A value the transport cannot read as RELIABLE or TRANSIENT_LOCAL is reported as `.bestEffort` or `.volatile`, so a subscriber QoS that asks for reliable or transient-local only when every listed publisher offers it matches all of them. A publisher whose node the transport cannot attribute is listed with `_NODE_NAME_UNKNOWN_` and `_NODE_NAMESPACE_UNKNOWN_`, as in `ros2 topic info -v`.

What a snapshot reflects depends on the transport:

| | wire Zenoh | wire DDS | RCL (`rmw_cyclonedds_cpp`) | RCL (`rmw_zenoh_cpp`) |
|---|---|---|---|---|
| Source | the router, asked for the publishers' liveliness tokens on every call | the local CycloneDDS discovery (`DCPSPublication`) and `ros_discovery_info` | rmw's local graph cache | rmw's local graph cache |
| Node name | always known | unknown until the node's `ros_discovery_info` record arrives, and for non-ROS writers | unknown for writers without `ros_discovery_info` | always known |
| A remote publisher that went away | gone on the next call | listed until its participant's lease expires | listed until its participant's lease expires | gone when its token is withdrawn or the router link drops |
| Right after the context opens | complete once the router answers | partial until discovery settles | partial until discovery settles | partial until the tokens arrive |
| Humble hosts | yes | yes | no | no |

On wire Zenoh a call waits at most 1.5 s for the router and throws the recoverable `TransportError.sessionUnhealthy` when the answer does not come; it never returns a partial list. zenoh-pico does not time out a query the router never finishes, so a call made while such a query is pending (for up to 10 s) throws at once, and after three abandoned queries of `topicGraph()`, or three of `graph()`, the session is graph-stalled: that call throws at once and `ROS2Context.isConnected` turns `false` until the context is rebuilt, while publishing and subscriptions keep working. On every transport, a shut-down context throws `TransportError.notConnected`, and so does a wire Zenoh session that has lost its router; neither is recoverable. Poll the graph (every few seconds), and do not read an early empty or partial result as "nothing is published". See the Discovering Topics article in the DocC documentation for choosing a subscriber QoS from the graph.

### Parameters, Actions, and runnable examples

Declare typed parameters (`node.declareParameter` + on-set veto callbacks; interoperates with `ros2 param list/set` and `/parameter_events`) and typed actions (`node.createActionServer` / `createActionClient` with goal handles and feedback `AsyncStream`; `handle.wrappedResult()` also returns the result a server sent with a canceled or aborted goal, such as MoveIt's `error_code`). End-to-end `talker` / `listener` demos modeled on `demo_nodes_cpp` — `swift run talker zenoh`, `swift run listener dds`, `swift run parameter-demo zenoh` — live under [`Sources/Examples/README.md`](Sources/Examples/README.md).

## Backends: RCL, with an internal wire fallback

Two backends sit behind one backend-agnostic umbrella API:

- **Native RCL backend** — the real upstream stack (`rcl` + `rmw_zenoh_cpp` / `rmw_cyclonedds_cpp`), so type hashes, QoS semantics, the node graph, and introspection match upstream by construction. **Apple:** prebuilt `CRos2` / `CRos2Zenoh` xcframeworks downloaded from the release URL, one rmw baked per build variant. They are built from ROS 2 Lyrical (`release-lyrical-20260807`: rcl 10.4, `rmw_cyclonedds_cpp` 4.1 with CycloneDDS 11.0.1, or `rmw_zenoh_cpp` 0.10.7 with Zenoh 1.10.1) and interoperate with Jazzy and Lyrical hosts (see "Interop" below). `Scripts/build-ros2-xcframework.sh` rebuilds them locally, and `SWIFT_ROS2_RCL_LOCAL=1` picks up the local build. The RCL backend is in the build graph **by default since 1.4.0** (opt out with `SWIFT_ROS2_DISABLE_RCL=1`). **Linux:** opt-in with `SWIFT_ROS2_ENABLE_RCL=1`; links a system ROS 2 install via `ROS2_RCL_PREFIX` and picks the rmw at runtime from the transport type.
- **Internal wire fallback** (pure-Swift over `zenoh-pico` / CycloneDDS, no `rcl`) — the original all-platforms backend, an implementation detail since 2.0.0, and the golden-byte oracle for the CDR / wire codecs.

> **Apple RCL xcframeworks are Apple silicon (arm64) only.** `CRos2` / `CRos2Zenoh` ship arm64 slices for iOS, the iOS Simulator, Mac Catalyst, macOS and (`CRos2` only) visionOS, while the wire xcframeworks (`CZenohPico` / `CCycloneDDS`) carry arm64 and x86_64 for the iOS Simulator, macOS and Mac Catalyst. Since RCL is on by default (1.4.0), the default graph therefore fails to build for x86_64 (typically with undefined `_rcl_*` / `_rmw_*` symbols) on an Intel Mac, in an x86_64 or universal iOS Simulator build (for example the Release configuration with a `generic/platform=iOS Simulator` destination and no `ARCHS=arm64`), and in Mac Catalyst or macOS builds that include x86_64 (Release and Archive builds default to arm64 + x86_64). If the app need not run on Intel Macs or in x86_64 simulators, build arm64 only and keep RCL: `ARCHS=arm64` (or `EXCLUDED_ARCHS[sdk=macosx*]=x86_64` for Mac Catalyst / macOS archives; `ONLY_ACTIVE_ARCH=YES` for simulator builds on an Apple silicon Mac). For an Intel Mac, or any build that must include x86_64, set `SWIFT_ROS2_DISABLE_RCL=1` instead (wire-only graph, which keeps x86_64). Arm64 Debug builds with "Build Active Architecture Only" are unaffected.

**The wire clients are not public API** (removed in 2.0.0): `ZenohClient` / `DDSClient` and the `SwiftROS2Zenoh` / `SwiftROS2DDS` products are gone — use `ROS2Context`. The wire runtime remains the internal fallback where RCL is not available; since it is internal, retiring it on a platform in a later minor release is non-breaking.

`ROS2Context` picks the backend per context from the `TransportConfig` type and the build graph (`makeDefaultSession(for:)` in [`Context.swift`](Sources/SwiftROS2/Context.swift)):

| Build graph | `.zenoh(locator:)` | `.ddsMulticast` / `.ddsUnicast` | `.rcl` / `.rclUnicast` |
|---|---|---|---|
| Apple, default (RCL on, `cyclonedds` rmw) | wire (zenoh-pico) | wire (CycloneDDS) | RCL + `rmw_cyclonedds_cpp` |
| Apple, `SWIFT_ROS2_RCL_RMW=zenoh` | RCL + `rmw_zenoh_cpp` | wire (CycloneDDS) | throws |
| Apple, `SWIFT_ROS2_DISABLE_RCL=1` | wire | wire | throws |
| Linux, default | wire | wire (system CycloneDDS) | throws |
| Linux, `SWIFT_ROS2_ENABLE_RCL=1` | RCL + `rmw_zenoh_cpp` | RCL + `rmw_cyclonedds_cpp` | RCL + `rmw_cyclonedds_cpp` |
| Windows | wire | wire with `CYCLONEDDS_DIR`, otherwise throws | throws |
| Android | wire | throws | throws |

"throws" = `ROS2Context(transport:)` throws `TransportError.unsupportedFeature`. On the default Apple graph only `.rcl` / `.rclUnicast` reach RCL.

The umbrella API is **unchanged** — most consumers need no change:

```swift
let ctx = try await ROS2Context(transport: .zenoh(locator: "tcp/192.168.1.85:7447"))
```

Code that built the 1.x wire clients only to hand them to `ROS2Context` drops the explicit construction; standalone uses (raw key-expression puts, wire-level subscribers) move to `node.createPublisher` / `node.createSubscription`. `SwiftROS2Wire` stays public; the CDR codec (`SwiftROS2CDR`) and the message protocols live in swift-ros2-rosidl, and the standard message types live in swift-ros2-common-interfaces. Full recipes in [`MIGRATION.md`](MIGRATION.md).

> **Per-variant nuance.** In the Apple zenoh-rmw RCL variant (`SWIFT_ROS2_RCL_RMW=zenoh`) the zenoh wire family is *physically absent* (zenoh-pico and the bundled zenoh-c export the same C symbols and cannot co-link), so `.zenoh(locator:)` resolves to `rcl` + `rmw_zenoh_cpp` there; that variant ships no visionOS slice (visionOS builds use the default graph). On Linux RCL builds both backends stay linked (rmw is a dlopen'd plugin), but every transport type resolves to RCL, and the rmw is process-global — one process serves one rmw at a time. **Windows RCL is deferred** — to be re-evaluated against Lyrical's Windows 11 Tier 1 binaries. **Android RCL** (full-`rcl` NDK cross-build) remains unsolved.

> **CycloneDDS per graph.** In the default Apple graph (cyclonedds RCL variant) the wire `.dds` transport runs on the CycloneDDS inside `CRos2` (11.0.1, type and topic discovery on, with the iOS Wi-Fi padding patch), so a binary carries one CycloneDDS. Wire-only graphs (`SWIFT_ROS2_DISABLE_RCL=1`) and the zenoh variant keep the bundled `CCycloneDDS` (the 0.10.5 fork).

### RCL backend: supported types and hosts

**Supported types.** The RCL backend hands messages to `rcl` through the type support of the ROS packages bundled in `CRos2` / `CRos2Zenoh` (and, on Linux, the system ROS 2 install), looked up by type name in generated registries under [`Sources/CRclBridge/Generated/`](Sources/CRclBridge/Generated) (`Scripts/regen-rcl-registry.sh` produces them). A type is usable over RCL only if its name is in the registry, which covers:

- Messages: `std_msgs` `Bool`, `Empty`, `Float64`, `Header`, `Int32`, `String`; `builtin_interfaces/Time`; `geometry_msgs` `Accel`, `Point`, `Point32`, `Pose`, `PoseStamped`, `Quaternion`, `Transform`, `TransformStamped`, `Twist`, `TwistStamped`, `Vector3`, `Vector3Stamped`, `Wrench`; `tf2_msgs/TFMessage`; `example_interfaces/String`; 27 `sensor_msgs` types (`Imu`, `Image`, `CompressedImage`, `CameraInfo`, `PointCloud2`, `PointField`, `NavSatFix`, `LaserScan`, `JointState`, `Joy`, `BatteryState`, `Range`, `Temperature`, and the rest of the list in the generated registry); the `rcl_interfaces` parameter messages; `action_msgs/GoalStatusArray`; and two consumer packages, `audio_common_msgs/AudioData` and `point_cloud_interfaces/CompressedPointCloud2`.
- Services: the six `rcl_interfaces` parameter services, `std_srvs` `Empty` / `SetBool` / `Trigger`, `example_interfaces` `AddTwoInts` / `Trigger`, `sensor_msgs/SetCameraInfo` and `action_msgs/CancelGoal`.
- Actions: `example_interfaces/Fibonacci` only.

Anything else, such as `nav_msgs/Odometry`, `std_msgs/Int8` or your own generated type, has no bundled type support:

- On `rmw_zenoh_cpp` (the Apple zenoh variant, and `.zenoh` on Linux RCL builds) creating the publisher or subscription throws `TransportError.unsupportedFeature` ("type … has no bundled typesupport"). Use the wire `.zenoh` transport for such types (the default Apple graph, `SWIFT_ROS2_DISABLE_RCL=1`, or Linux without `SWIFT_ROS2_ENABLE_RCL=1`), or bundle the type's package and add the type to the registry (`Scripts/build-ros2-xcframework.sh`, `Scripts/regen-rcl-registry.sh`).
- On `rmw_cyclonedds_cpp` publishers and subscriptions fall back to a raw-CDR writer or reader on a sibling CycloneDDS participant. That fallback is CycloneDDS-only and bypasses `rmw`.
- Services and actions have no fallback on either rmw: creating a server or client for an unlisted service or action type throws `TransportError.unsupportedFeature` ("service type … has no bundled typesupport", "action type …"), as an unbundled topic does on `rmw_zenoh_cpp`.

**Supported hosts.** The RCL backends are built from ROS 2 Lyrical and are tested against Jazzy and Lyrical hosts (see "Interop" below). Humble hosts are not supported over RCL: a Humble `rmw_zenoh_cpp` host receives no data, and a Humble `rmw_cyclonedds_cpp` host logs deserialization warnings. For a Humble host use the wire transports (wire `.zenoh(locator:)` with `distro: .humble`, and `.ddsUnicast(peers:)` / `.ddsMulticast(domainId:)`), which are what the default Apple graph and any build without RCL select; keep the build out of the zenoh variant (`SWIFT_ROS2_RCL_RMW=zenoh`) and do not set `SWIFT_ROS2_ENABLE_RCL=1` on Linux, since both route those transports to RCL.

### Interop (Apple RCL on Lyrical)

Tested Mac ↔ Ubuntu host, `ROS_DOMAIN_ID=123`, on the 2.2.0 release-candidate xcframeworks (`CRos2` / `CRos2Zenoh` from the release dry run, `SWIFT_ROS2_RCL_LOCAL=1`); this is historical evidence measured on 2.2.0, not a re-measurement of the current release, driving the `Sources/Examples` binaries against `ros2` CLI tools and `rclpy` servers on the host. The zenoh columns use the zenoh RCL variant (`SWIFT_ROS2_RCL_RMW=zenoh`); the four DDS columns (`.rcl` and wire `.dds`) use the default cyclonedds graph, where `.rcl` is the native RCL backend and `.dds` is the wire transport on the CycloneDDS inside `CRos2` (11.0.1). The wire `.dds` cells marked FAIL ¹ are pre-existing, not caused by this change (see footnote 1).

| Check | zenoh × Jazzy | zenoh × Lyrical (apt 0.10.6 / zenohd 1.10.1) | cdds `.rcl` × Jazzy | cdds `.rcl` × Lyrical | wire `.dds` × Jazzy | wire `.dds` × Lyrical |
|---|---|---|---|---|---|---|
| pub (Mac → host) | PASS | PASS / PASS | PASS | PASS | PASS | PASS |
| sub (host → Mac) | PASS | PASS / PASS | PASS | PASS | PASS | PASS |
| service, Mac server | PASS | PASS / PASS | PASS | PASS | PASS | PASS |
| service, Mac client | PASS | PASS / PASS | PASS | PASS | FAIL ¹ | FAIL ¹ |
| action, Mac server | PASS | PASS / PASS | PASS | PASS | PASS | PASS |
| action, Mac client | PASS | PASS / PASS | PASS | PASS | FAIL ¹ | FAIL ¹ |
| parameters (`ros2 param list` / `set` / `get`) | PASS | PASS / PASS | PASS | PASS | FAIL ¹ | FAIL ¹ |
| graph (`ros2 node list`, `topic info -v` RIHS01 hash) | PASS | PASS / PASS | PASS | PASS | FAIL ¹ | FAIL ¹ |
| unicast pub / sub (`rcl-unicast` / `dds-unicast`) | n/a | n/a | PASS / PASS | PASS / PASS | PASS / PASS | PASS / PASS |
| burst soak, 500 Hz IMU, 60 s, `received` / `published` | PASS (99.99 %) | PASS (99.87 %) / PASS, 2 of 3 runs ≥ 99 % (98.36, 99.98, 99.88 %) ² | PASS (99.99 %) | PASS (99.99 %) | PASS (99.99 %) | PASS (99.99 %) |

¹ These cells fail identically on the released 2.1.0 (wire-only, CycloneDDS 0.10.5) in this setup (no multicast between the two Wi-Fi hosts, the Mac as a host-side unicast peer), against both the Jazzy and the Lyrical host, so they are not caused by this change. They conflict with the 2.0.0 claim that DDS services, actions and `ros2 param` interoperate with `rmw_cyclonedds_cpp` (#115) and are under investigation (#200). Observed: the wire path publishes no `ros_discovery_info`, so host graph and parameter tools cannot find its nodes (`ros2 node list` is empty, `ros2 param` says `Node not found`, `topic info -v` reports an unknown node name; the graph cell does report the RIHS01 type hash correctly, only the node name is missing), and the Mac-side wire service and action clients time out without a reply from an `rmw_cyclonedds_cpp` server (`Service call failed: timeout`, `ActionError.acceptanceTimedOut`); the cause of the missing reply is not root-caused. The `.rcl` cells for the same checks pass. The wire DDS transport has since started publishing `ros_discovery_info` (#200): `ros2 node list`, `ros2 node info`, `ros2 param` and `topic info -v` find its nodes on Humble, Jazzy and Lyrical `rmw_cyclonedds_cpp` hosts. The record's gid layout follows the context's `distro` (24 bytes on Humble, 16 from Iron on), so pass the host's distribution to `ROS2Context`.

² Soak rule: a cell passes when `received` is at least 99 % of `published` (30000); where a run falls under 99 %, the cell is rated on 3 runs and passes with 2 of 3. Against zenohd 1.10.1 the first run lost about one second of echoes mid-run (`recv_per_s=451` in one window) and reached 98.36 %; the reruns delivered 29995 and 29963 of 30000.

Qualifiers:

- **Host NIC pin and Mac as peer.** The host's CycloneDDS was pinned to its live Wi-Fi NIC through `CYCLONEDDS_URI` (without the pin it picks a down interface). The test LAN, two Wi-Fi clients, did not forward `239.255.0.1` multicast between the Mac and the host, so every DDS cell ran with the Mac added as an explicit host-side peer (`<Peer address="<mac-ip>:38150"/>`, `SPDPInterval` 1 s) while the Mac used its default arms (`rcl`, `dds`); pure-multicast discovery failed on this LAN, so multicast discovery between the two machines could not be demonstrated here. The host-side `SPDPInterval` of 1 s was set after a first pass at the default interval (the first `.rcl` × Lyrical service-client attempt then failed with `Service did not appear`); all reported cells use the final configuration. The unicast cells (`rcl-unicast`, `dds-unicast`) additionally ran with host multicast disabled and exercise the generated discovery XML on CycloneDDS 11.0.1.
- **Jazzy host.** One native Jazzy sync (June 2026 packages): `rcl` 9.2.11, `rmw_cyclonedds_cpp` 2.2.3 with CycloneDDS 0.10.5, `rmw_zenoh_cpp` 0.2.9 with its own `rmw_zenohd` as the router. Older Jazzy syncs are not covered. The Jazzy soak relay is an `rclpy` pass-through (`topic_tools` is not installed there).
- **Lyrical host.** The `ros:lyrical` apt packages: `rcl` 10.4.5, `rmw_cyclonedds_cpp` 4.1.5 with CycloneDDS 11.0.1, `rmw_zenoh_cpp` 0.10.6 with zenoh-c 1.8.0. apt still ships 0.10.6, not the 0.10.7 / Zenoh 1.10.1 that the Mac side pins, so the zenoh × Lyrical column ran twice: against the apt `rmw_zenohd` 0.10.6 (the Mac logged 14 `Unknown token` ERROR lines against this router, in one cell only (action, Mac server), verdict unaffected; none against zenohd 1.10.1 or the Jazzy router; the cause is not established) and against a standalone `zenohd` 1.10.1 (`--listen tcp/0.0.0.0:7447 --no-multicast-scouting`). zenoh × Jazzy used the host's `rmw_zenohd` 0.2.9. The Lyrical soak relay is `ros2 run topic_tools relay`.
- **Not covered.** Route (b), the raw-CDR path for types outside the marshal registry, is not run against a host (every example publishes a registry type); it stays covered by the in-process `crcl-nonbundled*` loopbacks, now on one CycloneDDS.

### Known limitations

- **One publisher per topic on the wire DDS transports.** On `.ddsUnicast` / `.ddsMulticast` a context accepts one publisher per topic; creating a second one on the same topic throws `TransportError.publisherCreationFailed("Publisher already exists for topic: …")` until the node of the first is destroyed. Wire Zenoh and the RCL backends allow several publishers on one topic.
- **RCL against a Humble host.** Not supported (see "Supported hosts" above); use the wire transports. For example, an RCL DDS node on a Humble host does not appear in `ros2 node list`, and `ros2 param` cannot find it, while the wire DDS transport's node does.
- **Types without bundled type support over RCL** throw `TransportError.unsupportedFeature`; see "RCL backend: supported types and hosts" above.
- **Graph freshness on wire DDS and RCL.** `graph()` and `topicGraph()` read a local discovery cache there. Right after a context opens it can miss remote publishers (and, on wire DDS, name their nodes `_NODE_NAME_UNKNOWN_`) until discovery settles, and a remote publisher that went away without saying so stays listed until its participant's lease expires. See [Topic graph](#topic-graph).
- **Topic graph over RCL against a Humble host.** Not supported, like the rest of RCL against Humble: rmw cannot attribute the Humble host's publishers to their nodes. The wire transports list Humble publishers.
- **A `.stream` subscription buffers 100 messages even with a handler.** `messages` keeps the newest 100 messages whether or not anyone iterates it, so a `.stream` subscription of large messages that only uses its handler holds up to 100 of them. Use `delivery: .latestOnly` for those (see [Subscription delivery](#subscription-delivery)).

## API stability

2.0.0 opened the [SemVer](https://semver.org/spec/v2.0.0.html) contract that 1.0.0 inaugurated, and 3.x continues it: no minor or patch release breaks the public API; breaking changes require a major bump. The frozen 3.x surface covers the products of this package: `ROS2Context`, `ROS2Node`, `ROS2Publisher`, `ROS2Subscription`, `ROS2Service`, `ROS2Client`, `ROS2ActionServer`, `ROS2ActionClient`, `QoSProfile`, `TransportConfig`, the 3.1 additions `SubscriptionDelivery`, `TopicInfo`, `EndpointQoS` and `ActionWrappedResult`, the 3.4 additions `ROS2Graph`, `ServiceInfo`, `SubscriptionOptions`, `ROS2RawSubscription` and `ROS2RawMessage`, and the public `SwiftROS2Wire` / `SwiftROS2Transport` types (the transport sessions, the RCL client and the action transport plumbing are `package`, not part of it). Message types follow [swift-ros2-common-interfaces](https://github.com/swift-ros2/swift-ros2-common-interfaces)' own 1.x contract, and the CDR codec and protocols follow [swift-ros2-rosidl](https://github.com/swift-ros2/swift-ros2-rosidl)'s. Retiring the internal wire fallback per platform in minors is non-breaking. See [`MIGRATION.md`](MIGRATION.md) for the 2.x → 3.0 split (including the API removed before the 3.0 freeze and the changes ROS 2 tools see on the wire), the 1.x → 2.0 wire-client removal and the internal-plumbing demotions made at the 1.0 cut. New ROS 2 distributions are added to `ROS2Distro` in minor releases (the yearly May release), so code that switches over `ROS2Distro` must include a `default` branch.

## Features

- **Dual transport, two backends, one API.** The `TransportConfig` type picks the transport and the build graph picks the backend behind it (see the routing table under [Backends](#backends-rcl-with-an-internal-wire-fallback)). Switch transports with a single `TransportConfig` change.
- **No mandatory `rcl` toolchain.** Apple downloads prebuilt xcframeworks (including the RCL variants); Linux uses a system ROS 2 install for RCL; the wire path needs no ROS 2 install at all (Windows resolves CycloneDDS via `vcpkg`; Android is Zenoh-only).
- **Swift-native API.** `async`/`await` everywhere, `AsyncStream` subscriptions, `Sendable`, structured concurrency, no opaque pointer juggling above the FFI seam.
- **Latest-only delivery** — `delivery: .latestOnly` keeps only the newest message and runs the handler on the subscription's own queue, so a slow handler of large messages never blocks the transport or piles up memory; the `handler:` overload attaches the handler before the first sample can arrive, transient-local replays included. See [Subscription delivery](#subscription-delivery).
- **Raw messages** — `createRawSubscription` delivers the serialized messages of a topic by the name of its type, without a Swift type for it. See [Raw messages](#raw-messages).
- **Graph** — `ROS2Context.graph()` lists the domain's published topics with their ROS types and each publisher's QoS and node, the subscribed topics with each subscription's QoS and node, and the services with their types and servers, over wire Zenoh, wire DDS and RCL; `topicGraph()` lists the topics alone. See [Graph](#graph) and [Topic graph](#topic-graph).
- **Multi-distro.** Humble, Jazzy, Kilted, Lyrical, Rolling — select via `ROS2Distro` (Zenoh defaults to Jazzy). Every entity sends and receives its type with the layout and type hash of the context's `distro`: the node asks the type for `typeInfo(for: distro)` and builds its CDR codecs with `CDREncoder(distro:)` / `CDRDecoder(data:distro:)`. That covers schema differences after Humble (e.g. `sensor_msgs/Range.variance`) and, with types generated by swift-ros2-rosidl 1.1 or later, fields and hashes that differ among Jazzy and later distributions (a field Lyrical adds goes out on Lyrical and Rolling only, with the Lyrical hash).
- **Standard messages in their own package.** The `sensor_msgs`, `geometry_msgs`, `std_msgs`, `tf2_msgs`, … Swift types live in [swift-ros2-common-interfaces](https://github.com/swift-ros2/swift-ros2-common-interfaces), on the pure-Swift XCDR v1 encoder + decoder from [swift-ros2-rosidl](https://github.com/swift-ros2/swift-ros2-rosidl).
- **Services & Actions** — `rclcpp` / `rclpy`-shaped `ROS2Service` / `ROS2Client` and typed `ROS2ActionServer<H>` / `ROS2ActionClient<A>` (goal handles, feedback `AsyncStream`, cancellation) over both transports, all distros.
- **Parameters** — every `ROS2Node` declares typed parameters with descriptors / ranges, auto-registers the six standard `rcl_interfaces` services, and publishes `/parameter_events`; interoperates with `ros2 param`.
- **Code generation from IDL** lives in swift-ros2-rosidl: the `swift-ros2-gen` CLI and the SwiftPM build plugin emit `ROS2Message` / `ROS2ServiceType` / `ROS2Action` conformances from `.msg` / `.srv` / `.action`.

## Platforms

| Platform     | Minimum target                          | Integration path                                                | Transports   |
|--------------|-----------------------------------------|-----------------------------------------------------------------|--------------|
| iOS / iPadOS | 16.0                                    | `binaryTarget` xcframework                                       | Zenoh + DDS  |
| macOS        | 13.0                                    | `binaryTarget` xcframework                                       | Zenoh + DDS  |
| Mac Catalyst | 16.0                                    | `binaryTarget` xcframework                                       | Zenoh + DDS  |
| visionOS     | 1.0                                     | `binaryTarget` xcframework                                       | Zenoh + DDS  |
| Linux        | Ubuntu 22.04 / 24.04 (x86_64, aarch64)  | `zenoh-pico` source build + `pkg-config` for DDS                | Zenoh + DDS (Zenoh only without CycloneDDS) |
| Windows      | Windows 10 / 11 (x86_64)                | `zenoh-pico` source build (Winsock) + `vcpkg` for DDS           | Zenoh + DDS  |
| Android      | API 28+ (arm64-v8a, x86_64)             | `zenoh-pico` source build (Bionic, unix backend)                | Zenoh only (umbrella API) |

**Linux without CycloneDDS builds Zenoh only.** On Linux the manifest looks for `CycloneDDS.pc` in `PKG_CONFIG_PATH`, `PKG_CONFIG_LIBDIR` and the standard pkg-config directories. If it is not there (a plain `swift` container, the Swift Package Index builders), the DDS targets are left out of the build graph and `.dds` throws `TransportError.unsupportedFeature`; `.zenoh` works as usual. Set `SWIFT_ROS2_DISABLE_DDS=1` to leave DDS out even when CycloneDDS is installed. `SWIFT_ROS2_ENABLE_RCL=1` needs CycloneDDS and stops the manifest with an error without it. Apple and Windows are unchanged.

Swift 5.9+ on Apple; CI uses Swift 6.4.2 on Linux, Windows, and Android and Xcode 26.4.1 (Swift 6.3.1) on macOS; the RCL Lyrical lane uses Swift 6.4.0, the first toolchain built for Ubuntu 26.04. By worldwide market share ([Statcounter, March 2026](https://gs.statcounter.com/os-market-share)) swift-ros2 covers **≈99.7%** of the mobile market and **≈90.7%** of identifiable device share — nearly every consumer device you might attach to a ROS 2 graph. Non-host Apple slices are built end-to-end by [`release-xcframework.yml`](.github/workflows/release-xcframework.yml) at tag time; per-push iOS / visionOS / Mac Catalyst runtime validation comes from Conduit rather than CI. Architecture: [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md).

## Installation

### Apple (recommended)

```swift
// swift-tools-version: 5.9
// Package.swift
import PackageDescription

let package = Package(
    name: "YourApp",
    platforms: [.macOS(.v13), .iOS(.v16)],   // required for a macOS package
    dependencies: [
        .package(url: "https://github.com/swift-ros2/swift-ros2.git", from: "3.7.0"),
        .package(url: "https://github.com/swift-ros2/swift-ros2-common-interfaces.git", from: "1.0.0"),
    ],
    targets: [
        .executableTarget(name: "YourApp", dependencies: [
            .product(name: "SwiftROS2", package: "swift-ros2"),
            .product(name: "CommonInterfaces", package: "swift-ros2-common-interfaces"),
        ]),
    ]
)
```

`swift build` downloads the pinned xcframeworks in seconds — no CMake, no local bootstrap. Since 1.4.0 that includes the RCL xcframework (`CRos2`); set `SWIFT_ROS2_DISABLE_RCL=1` in the environment that resolves packages (for Xcode, the environment Xcode itself runs in) to keep a wire-only graph (needed on an Intel Mac or for any build that must include x86_64; arm64-only builds keep RCL: the RCL xcframeworks are arm64-only, see [Backends](#backends-rcl-with-an-internal-wire-fallback)). `import SwiftROS2` exposes `ROS2Context` / `ROS2Node` / `ROS2Publisher` / `ROS2Subscription` and transitively links the backends; `SwiftROS2` is the product to depend on. (The URL pin points at the assets of the latest release that changed them, bumped in a PR after that tag; 2.3.1, 2.3.2, 3.0 and 3.1 change only source-built code, so they keep the 2.3.0 assets; from 3.0.2, `CZenohPico` comes from the 3.0.2-rc.1 assets, which carry the zenoh-pico large-message and mixed-frame batch fixes; from 3.2.0 it comes from the 3.2.0-rc.1 assets, built from zenoh-pico 1.10.2, and from 3.3.0 from the 3.3.0-rc.1 assets, which add the lost-router fix and 16 KB batches over TCP, and which later releases keep; from 3.6.0, `CCycloneDDS` and `CRos2` come from the 3.6.0-rc.1 assets, whose CycloneDDS carries services and actions to `rmw_fastrtps_cpp` and pads short datagrams without growing a message; `CRos2Zenoh` stays on the 2.3.0 assets. Pinning `from: "X.Y.Z"` resolves to the X.Y.Z commit; tracking `main` always picks up the latest pinned binaries.)

A package without `platforms:` builds for SwiftPM's default deployment target (macOS 12 with current toolchains), below what swift-ros2 and swift-ros2-common-interfaces require (macOS 13, iOS 16), so a new macOS command-line package that omits it stops with `The package product 'SwiftROS2-product' requires minimum platform version 13.0 for the macOS platform, but this target supports 12.0`. An Xcode app target gets its deployment target from the project instead; set it to iOS 16 / macOS 13 or later.

The binary xcframeworks (`CZenohPico`, `CCycloneDDS` and, unless `SWIFT_ROS2_DISABLE_RCL=1`, `CRos2`) are downloaded from the GitHub release the first time the package is resolved, in `swift build` or in Xcode's "Resolve Package Versions", so that first resolve needs network access to `github.com` and a cold CI runner pays the download once.

**iOS and iPadOS: local network permission.** Both LAN transports talk to hosts on the local network, and since iOS 14 the system asks the user for permission before an app does that. Add `NSLocalNetworkUsageDescription` to the app's `Info.plist` with a sentence that says why (for example, "Connects to your ROS 2 host to publish and subscribe to topics."). Without it the prompt never appears and connections to the Zenoh router or the DDS peers fail. `NSBonjourServices` lists the Bonjour service types an app browses or advertises (Conduit declares `_zenoh._tcp` and `_ros._tcp`); swift-ros2 itself discovers DDS participants with CycloneDDS's own SPDP traffic, not Bonjour, so the key only matters if your app also uses Bonjour. DDS multicast discovery is multicast traffic, which Apple additionally gates behind the Multicast Networking entitlement (`com.apple.developer.networking.multicast`, granted by Apple on request); `.ddsUnicast(peers:)` avoids that requirement. See Apple's [Local Network Privacy](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy) technote for the details.

### Linux

```bash
sudo apt install ros-jazzy-cyclonedds        # or ros-humble / ros-lyrical / ros-rolling
git clone --recursive https://github.com/swift-ros2/swift-ros2.git && cd swift-ros2
bash Scripts/build-linux-deps.sh             # verifies pkg-config finds CycloneDDS

# Re-export in the current shell — build-linux-deps.sh sets these only in its subprocess.
source /opt/ros/jazzy/setup.bash
export PKG_CONFIG_PATH=/opt/ros/jazzy/lib/$(uname -m)-linux-gnu/pkgconfig:$PKG_CONFIG_PATH

swift build
swift test                                    # tests that need a router or a ROS 2 host skip unless their environment variable is set
```

#### Using the package from your own project

A project that depends on swift-ros2 compiles the same C sources as this repository, so it needs the same system setup. Without it `swift build` stops with `fatal error: 'dds/dds.h' file not found` in `CDDSBridge` (checked on `swift:6.3.1-noble`, which has `pkg-config` but no CycloneDDS): the `CCycloneDDS` system library gets its include and library paths from `pkg-config` (package name `CycloneDDS`) and nothing else.

1. **Swift.** Swift 5.9 is the manifest's minimum (`swift-tools-version: 5.9`); CI and the Linux walkthrough use Swift 6.4.2 on Ubuntu 22.04 and 24.04 (x86_64 and aarch64), so prefer 6.4.x.
2. **Build tools.** `pkg-config` and `git` (the `swift` Docker images have both). SwiftPM clones the `vendor/zenoh-pico` and `vendor/cyclonedds` submodules when it resolves the package and compiles zenoh-pico itself, so no CMake step is needed.
3. **CycloneDDS development files and `CycloneDDS.pc`**, from one of:
   - **Ubuntu 24.04:** `sudo apt install cyclonedds-dev` (CycloneDDS 0.10.4). It puts the headers, `libddsc` and `CycloneDDS.pc` on the default paths, so nothing else is needed to build and run.
   - **ROS 2 apt repository:** `sudo apt install ros-<distro>-cyclonedds` (`humble`, `jazzy`, `kilted`, `lyrical`, `rolling`; CycloneDDS 0.10.5 on Jazzy; CI uses this) after [adding the ROS 2 apt source](https://docs.ros.org/en/jazzy/Installation/Ubuntu-Install-Debs.html#setup-sources). It installs under `/opt/ros/<distro>`, outside the default search paths, so set `PKG_CONFIG_PATH` for the build and make `libddsc.so.0` loadable for the run:

     ```bash
     export PKG_CONFIG_PATH=/opt/ros/jazzy/lib/$(uname -m)-linux-gnu/pkgconfig:$PKG_CONFIG_PATH
     pkg-config --exists CycloneDDS && echo ok     # must print ok before swift build
     swift build
     export LD_LIBRARY_PATH=/opt/ros/jazzy/lib/$(uname -m)-linux-gnu:$LD_LIBRARY_PATH   # or: source /opt/ros/jazzy/setup.bash
     ```

   - A [CycloneDDS](https://github.com/eclipse-cyclonedds/cyclonedds) 0.10.x built from source, with its `pkgconfig` directory on `PKG_CONFIG_PATH`.

   Without the `PKG_CONFIG_PATH` step the ROS package fails with the same `'dds/dds.h' file not found`, and without the `LD_LIBRARY_PATH` step the built executable stops with `error while loading shared libraries: libddsc.so.0`.

Declare the same dependencies as on Apple; a `platforms:` array is only needed for the Apple platforms and is harmless on Linux. The CycloneDDS development files are needed even if you only use Zenoh, because the DDS family is part of the Linux build graph.

### Windows

Both transports. Zenoh builds from source with no extra setup; DDS resolves CycloneDDS through [vcpkg](https://vcpkg.io). Requires Swift 6.4.2. Without `CYCLONEDDS_DIR`, the manifest stays Zenoh-only.

```powershell
vcpkg install cyclonedds:x64-windows
$env:CYCLONEDDS_DIR = "$env:VCPKG_ROOT\installed\x64-windows"
$env:Path = "$env:CYCLONEDDS_DIR\bin;$env:Path"   # so ddsc.dll resolves at runtime
```

Then add the same `.package(url:)` dependency as Apple. `swift build` threads `-I<dir>/include` + `-L<dir>/lib` into CDDSBridge from `CYCLONEDDS_DIR` — no `setup.bash` / `PKG_CONFIG_PATH` step.

### Android (cross-compile from macOS or Linux)

Install the Swift 6.4.2 Android SDK (see [Getting Started with the Swift SDK for Android](https://www.swift.org/documentation/articles/swift-sdk-for-android-getting-started.html) on swift.org), install Android NDK r30, then run the bundled `setup-android-sdk.sh` once to symlink the NDK sysroot into place (see the same page for the exact incantation). The script accepts an older NDK and the build passes with it, but the app then fails to load on the device (`cannot locate symbol "_ZNSt6__ndk113__hash_memoryEPKvm" referenced by libswiftCore.so`): the SDK's Swift runtime needs the `libc++_shared.so` of r30, which also has to be packaged with the app.

```bash
swift sdk install <android-sdk-url> --checksum <sha>
SWIFT_ROS2_TARGET_OS=android swift build --swift-sdk aarch64-unknown-linux-android28
# or x86_64-unknown-linux-android28 for emulator targets
```

`SWIFT_ROS2_TARGET_OS=android` is **required** for any cross-compile — SwiftPM evaluates manifest-scope `#if os(...)` against the host, so without it a Linux host pulls in the un-buildable DDS path and a macOS host never source-builds `zenoh-pico`. The value is allow-list-validated (`{android, apple, linux, windows}`); typos fail the manifest compile. The `SwiftROS2` umbrella builds on Android (Zenoh-only): `.dds` transports throw `TransportError.unsupportedFeature`.

## Packages

swift-ros2 is split into three packages in the [`swift-ros2`](https://github.com/swift-ros2) organization:

| Package | Role |
|---|---|
| [swift-ros2](https://github.com/swift-ros2/swift-ros2) (this repository) | The runtime: transports (Zenoh, DDS, RCL), `ROS2Context` / `ROS2Node`, services, actions and parameters. |
| [swift-ros2-rosidl](https://github.com/swift-ros2/swift-ros2-rosidl) | The XCDR v1 codec (`SwiftROS2CDR`), the `ROS2Message` protocols and `ROS2Distro` (`SwiftROS2Messages`), the runtime interface types (`BuiltinInterfaces`, `UniqueIdentifierMsgs`, `ActionMsgs`, `RclInterfaces`), and the IDL code generator (`swift-ros2-gen`, `SwiftROS2GenPlugin`). |
| [swift-ros2-common-interfaces](https://github.com/swift-ros2/swift-ros2-common-interfaces) | The generated standard message packages (`sensor_msgs`, `geometry_msgs`, `std_msgs`, …), one library per ROS package. |

swift-ros2 depends on swift-ros2-rosidl only; it never depends on swift-ros2-common-interfaces, so you add that package for the message types you use:

```swift
.package(url: "https://github.com/swift-ros2/swift-ros2.git", from: "3.7.0"),
.package(url: "https://github.com/swift-ros2/swift-ros2-common-interfaces.git", from: "1.0.0"),
// target:
.product(name: "SwiftROS2", package: "swift-ros2"),
.product(name: "CommonInterfaces", package: "swift-ros2-common-interfaces"),
```

```swift
import SwiftROS2
import CommonInterfaces   // every standard package; or import single modules such as `SensorMsgs`, `StdMsgs`, `GeometryMsgs`
```

`import SwiftROS2` re-exports the swift-ros2-rosidl runtime modules (CDR, the protocols, `ROS2Distro`), so a project that only needs the runtime needs one import. The targets inside this package are described in [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md).

`CZenohPico` / `CCycloneDDS` are link-only C targets, consumed at the C level by `CZenohBridge` / `CDDSBridge` and **never `import`ed from Swift** (a CI lint guards against it).

### Code generation

Code generation moved to swift-ros2-rosidl; see its [README](https://github.com/swift-ros2/swift-ros2-rosidl#readme) for `swift-ros2-gen`, the build plugin and the hash oracle.

## Versioning

Tags follow Apple-ecosystem bare semver (no `v` prefix): `0.2.0`, `1.0.0-rc.1`, … The [release workflow](.github/workflows/release-xcframework.yml) fires on any tag matching `[0-9]*.[0-9]*.[0-9]*` (optionally `-qualifier`). It creates the GitHub release with the tag's `CHANGELOG.md` section followed by the merged pull requests (a pre-release for a `-qualifier` tag; Latest only for the highest final version), then attaches the xcframeworks + `.checksum` files to that release. It builds a group of xcframeworks for all six Apple slices only when the group's inputs changed since the previous release tag (`Scripts/build-xcframework.sh` and the `vendor/` submodules for `CZenohPico` / `CCycloneDDS`; `Scripts/build-ros2-xcframework.sh` and `Scripts/ros2/` for `CRos2` / `CRos2Zenoh`); an unchanged group carries the previous release's assets, byte for byte. After a toolchain change (runner image, Xcode), run the workflow by hand with `force_build`. Add the CHANGELOG section before tagging: the workflow fails without it. When a release rebuilds assets that should ship, the pin URL + checksums are bumped in a follow-up PR (each `.checksum` asset holds the zip's `swift package compute-checksum` value).

## Release history

Each release has a [GitHub release](https://github.com/swift-ros2/swift-ros2/releases) with full notes; headlines below.

| Tag        | Date       | Headline                                                                                              |
|------------|------------|-------------------------------------------------------------------------------------------------------|
| **3.7.0**  | 2026-12-30 | **When a message was sent.** `ROS2RawMessage.sourceTimestamp` is the time at which the sender published a message, on wire Zenoh, wire DDS and RCL, so a recording keeps the distances between messages that a network held back and delivered together. `ROS2Node.createRawSubscription` also reads the events of a service and the feedback of an action, which its documentation had excluded. Additive; the binary targets keep their assets. |
| 3.6.0      | 2026-12-29 | **Services and actions with Fast DDS.** Over wire DDS a client calls the services and actions of nodes on `rmw_fastrtps_cpp`, the default RMW of ROS 2, and on Apple platforms a server answers their calls; both were lost or read wrongly before. Small messages of a fixed size (`Bool`, `Vector3`, `Twist`) reach such nodes from Apple platforms. Apple builds get both through the 3.6.0-rc.1 `CCycloneDDS` and `CRos2` assets. On Linux and Windows a server needs a CycloneDDS with the changes of the wire fork to answer a Fast DDS client. No public declaration changes. |
| 3.5.0      | 2026-12-26 | **Types an app was not built with.** Every endpoint of `ROS2Context.graph()` carries the hash of its type (from Jazzy on), `ROS2Node.typeDescription` asks a node what a type is, and `ROS2Node.createRawClient` calls a service by the name of its type with serialized bytes. With `SwiftROS2Dynamic` of swift-ros2-rosidl 1.5.0 an app reads any topic and calls any service of a robot. Additive; the binary targets keep their assets. |
| 3.4.1      | 2026-12-25 | **Refused cancels, and DDS domains that close.** `ActionGoalHandle.cancel()` throws when an rclpy action server refuses the cancel, which it answered as if the goal were canceling. A wire DDS domain on CycloneDDS 0.10 closes without a packet to itself, so where a firewall drops that packet the next session no longer waits forever. Patch; the binary targets keep their assets. |
| 3.4.0      | 2026-12-25 | **Services, subscriptions and raw messages.** `ROS2Context.graph()` lists the services of a ROS domain and the topics something subscribes to beside the published topics, with the node behind each, on wire Zenoh, wire DDS and RCL. `ROS2Node.createRawSubscription` subscribes to a topic by the name of its type and delivers the serialized bytes, for types an app has no Swift code for. `SubscriptionOptions(historyTimeout:)` lets a subscription wait longer for a large latched message on a slow wire Zenoh link. Android builds need NDK r30. Additive; the binary targets keep their assets. |
| 3.3.0      | 2026-12-10 | **A lost router in seconds, 16 KB batches.** Wire Zenoh notices a router that closed the connection at once, without the core each session spun before, and one that stopped answering in about 11 s instead of the router's lease (Linux, Android and Apple); it sends and receives 16 KB batches over TCP instead of 2 KB, which cuts the router's work for large messages (900 KB at 30 Hz: the router's CPU 48 → 8 %). Apple builds get both through the 3.3.0-rc.1 `CZenohPico` asset. No public declaration changes. |
| 3.2.0      | 2026-11-28 | **zenoh-pico 1.10.2.** Wire Zenoh moves from zenoh-pico 1.7.1 to 1.10.2 on every platform; Apple builds get it through the 3.2.0-rc.1 `CZenohPico` asset. A crash with more than four subscribers or queryables on one key expression and one on an error reply behind another message in a frame are gone, a session that lost its router is closed instead of leaked, a subscription can be cancelled from a `.stream` handler, and `topicGraph()` no longer comes back short. One thread now serves a wire Zenoh session, so a `.stream` handler that blocks for seconds can cost the session, and `cancel()` waits for the handler that is running; see [`MIGRATION.md`](MIGRATION.md). No public declaration changes. |
| 3.1.2      | 2026-11-12 | **Zenoh-only build without CycloneDDS.** On Linux, and on Android cross-built from Linux, the DDS targets drop out of the build graph when `CycloneDDS.pc` is not found, so the package builds on hosts without CycloneDDS such as the Swift Package Index; `.dds` then throws `unsupportedFeature`, and `SWIFT_ROS2_DISABLE_DDS=1` forces the same graph. Linux with CycloneDDS, Apple and Windows are unchanged. Patch; the binary targets keep their assets. |
| 3.1.1      | 2026-11-05 | **DDS discovery config applies on reconnect.** Changing wire DDS unicast peers or the network interface no longer needs an app relaunch: when every session of a domain is closed, the next session with a different discovery config re-creates the domain; a different config while sessions are open fails loudly. Patch; the binary targets keep their assets. |
| 3.1.0      | 2026-10-29 | **Topic graph and delivery modes.** `ROS2Context.topicGraph()` lists a domain's topics with their types and publisher QoS on wire Zenoh, wire DDS and RCL; `SubscriptionDelivery` adds latest-only and handler-at-creation subscriptions; types whose layout or hash differs among Jazzy and later go out in the context's distribution; `ActionGoalHandle.wrappedResult(timeout:)` returns the result of canceled and aborted goals. Additive; the binary targets keep their assets. |
| 3.0.2      | 2026-10-17 | **Zenoh sessions stay up with mixed reliability.** Wire Zenoh sessions no longer drop when one router batch mixes reliable and best-effort samples, as a ROS 2 host with both kinds of publishers produces; Apple builds get it through the 3.0.2-rc.1 `CZenohPico` asset. Patch. |
| 3.0.1      | 2026-10-16 | **Large Zenoh messages and DDS unicast peers.** Wire Zenoh receives messages larger than 4 KB (up to 64 MiB) and keeps receiving after the router drops one; Apple builds get it through the 3.0.1-rc.1 `CZenohPico` asset. A DDS unicast peer now reaches every ROS 2 node on a Linux host, not only one. Patch. |
| 3.0.0      | 2026-10-16 | **Three packages.** The CDR codec, message protocols and generator moved to [swift-ros2-rosidl](https://github.com/swift-ros2/swift-ros2-rosidl) 1.0.0, and the standard messages to [swift-ros2-common-interfaces](https://github.com/swift-ros2/swift-ros2-common-interfaces) 1.0.0. Wire Zenoh announces real nodes with a GID per publisher and keys services by their service hashes. Wire DDS nodes appear in the ROS graph. Ctrl-C works with DDS contexts on macOS. Breaking; see [`MIGRATION.md`](MIGRATION.md). |
| 2.3.2      | 2026-10-12 | **Teardown off the cooperative pool.** `ROS2Context.shutdown()`, `ROS2Node.destroy()` and `ROS2ParameterClient.close()` run their blocking closes on a per-context serial queue, so teardowns during a network stall no longer starve Swift's cooperative thread pool; the teardowns of one context run one at a time. Patch; the binary targets stay on the 2.3.0 assets. |
| 2.3.1      | 2026-10-11 | **Wire Zenoh after a router loss.** A session that lost its router now reports unknown matching and `isConnected == false`, `publish` throws the recoverable `TransportError.sessionUnhealthy`, and closing such a session after the loss is detected no longer crashes (a crash present in 2.3.0). Patch; the binary targets stay on the 2.3.0 assets. |
| 2.3.0      | 2026-10-10 | **Matched subscriptions, TRANSIENT_LOCAL on wire Zenoh, zenoh-pico 1.7.1.** `ROS2Publisher.hasMatchedSubscriptions` and `onMatchedSubscriptionsChanged(_:)` report whether anyone listens (Zenoh, DDS and RCL); TRANSIENT_LOCAL is served on wire Zenoh through zenoh-pico's advanced publisher, so late-joining rmw_zenoh subscribers get the cache; the vendored zenoh-pico moves to 1.7.1. Additive. |
| 2.2.0      | 2026-10-09 | **Apple RCL on ROS 2 Lyrical.** `CRos2` / `CRos2Zenoh` (renamed) are built from Lyrical and interoperate with Jazzy and Lyrical hosts; the default graph links one CycloneDDS (11.0.1). |
| 2.1.0      | 2026-10-08 | **ROS 2 Lyrical Luth.** `ROS2Distro.lyrical` joins the modern wire group (same key expressions and type hashes as Jazzy); the hash oracle gains a required Lyrical lane and a weekly run. New distributions ship in minors by policy. |
| 2.0.0      | 2026-09-22 | **Wire clients leave the public API.** `ZenohClient` / `DDSClient` and their products removed; DDS service/action interop with `rmw_cyclonedds_cpp` fixed (#115); `ActionGoalHandle.result()` without a timeout no longer traps (#190). Wire runtime stays as the internal fallback. |
| 1.4.0      | 2026-09-21 | **Bridge to 2.0.** Umbrella API on Android / DDS-less Windows; first tag carrying RCL-default-on + the wire-client deprecation; fixes #116, #162, #176. |
| 1.3.0      | 2026-07-13 | **RCL everywhere it can reach.** Native `rcl` + `rmw_zenoh_cpp` / `rmw_cyclonedds_cpp` backend, opt-in via `SWIFT_ROS2_ENABLE_RCL=1`, on Apple (prebuilt xcframeworks) and Linux (system ROS 2 install). Parity matrix across latency / correctness / resource axes for both rmws. Additive except the new `TransportType.rcl` case, which breaks exhaustive `switch`es (#119–#172). |
| 1.2.0      | 2026-06-06 | **Source-timestamp publish overload** — additive `publish(_:timestamp:sequenceNumber:)` (#117). |
| 1.1.0      | 2026-05-06 | **Parameter API** — typed declares, the six `rcl_interfaces` services, `/parameter_events`, `ROS2ParameterClient` (#102–#107). |
| 1.0.0      | 2026-05-05 | **API stability promise (1.x SemVer freeze)** — plumbing types pulled out of the public surface; end-user types unchanged. |
| 0.9.0      | 2026-05-04 | **`swift-ros2-gen`** — IDL → Swift code generator (CLI + SwiftPM plugin) + `verify-hash-oracle` CI. |
| 0.8.0      | 2026-05-03 | **Actions + DDS on Windows** — typed `ROS2ActionServer` / `ROS2ActionClient`; CycloneDDS on Windows via vcpkg. |
| 0.7.0      | 2026-05-01 | **Services** — typed `ROS2Service` / `ROS2Client` over Zenoh and DDS. |
| 0.6.0      | 2026-04-24 | **Android** — arm64-v8a + x86_64 via the Swift Android SDK (Zenoh only). |
| 0.5.0      | 2026-04-24 | **Windows x86_64** — three-arm `Package.swift` split, `zenoh-pico` source build (Zenoh only). |
| 0.4.0      | 2026-04-20 | **DDS subscriber** — `CDDSBridge` fragchain reader; `swift run listener dds`. |
| 0.3.0      | 2026-04-19 | **API rename (breaking)** — drop `Default` prefix from `ZenohClient` / `DDSClient`; Linux arm64 + Rolling + Humble CI. |
| 0.2.0      | 2026-04-18 | **Initial public release** — Publisher + Subscriber, XCDR v1 codec, Jazzy + Humble wire, dual transport. |

## Roadmap

Concrete deliverables, not aspirational vapor.

**Near-term (additive, 3.x):** TF / TF2 runtime layer (`TransformBroadcaster`, `Buffer` + `TransformListener`, mirroring `tf2_ros`); logging / `/rosout` (`Logger` on `ROS2Node`, bridging `os.Logger`).

**Medium-term:** DDS on Android (blocked on `ddsrt`'s CMake-time header generation under the NDK; likely a prebuilt `.artifactbundle`); XCDR2 wire format; `LifecycleNode` (nine-state machine + `lifecycle_msgs`); composition / intra-process short-circuit; discovery control (`ROS_AUTOMATIC_DISCOVERY_RANGE`, `ROS_STATIC_PEERS`).

**Stretch:** Linux static `.artifactbundle`; `watchOS` / `tvOS` slices; OpenXR-on-Android for Quest / Pico; rosbag2 (`mcap`) read/write; DDS Security; action-server fan-out; a minimal `xacro` / URDF parser.

## Contributing

PRs welcome. The wire fixtures in [`Tests/SwiftROS2WireTests/`](Tests/SwiftROS2WireTests/) are the canonical guardrails (the golden CDR tests live in swift-ros2-rosidl) — keep them green. [`Tests/SwiftROS2IntegrationTests/`](Tests/SwiftROS2IntegrationTests/) holds the tests that need a live peer, and each skips unless its environment variable is set: `ZENOH_ROUTER=tcp/<host>:7447` (a Zenoh router; CI starts a loopback `zenohd`), `ZENOH_TEST_ROUTER_CONTAINER=<name>` (additionally, the Docker container running that router, for the router-loss tests), and `LINUX_IP=<host>` (a ROS 2 host running the matching CLI subscriber or publisher; CI cannot run these). Some LAN tests also need an RCL build and `RCL_SVC_EXPECT_CALL=1`; see the header of each test file. Lint with `swift format lint --strict --configuration .swift-format Package.swift Sources Tests` before pushing — CI fails lint before any build matrix runs.

## License

Apache License 2.0. See [LICENSE](LICENSE).
