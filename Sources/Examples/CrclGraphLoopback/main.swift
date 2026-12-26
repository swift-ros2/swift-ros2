// crcl-graph-loopback — topic graph gate on the RCL backend.
//
// One process, two rcl contexts on one domain. The publisher context runs node
// `graph_pub` in `/graph_ns` with
//
//   /graph_ns/map   std_msgs/msg/String  reliable, transient-local (.latched)
//   /graph_ns/scan  sensor_msgs/msg/Imu  best effort, volatile (.sensorData)
//   a Fibonacci action server `fibonacci` (its hidden
//   /graph_ns/fibonacci/_action/feedback and /_action/status topics, and its
//   three hidden services)
//   a Trigger server `reset`, and a Trigger client `elsewhere` without a server
//   a subscription to /graph_ns/map (.latched), and one to /graph_ns/command
//   (.sensorData), which nothing publishes
//
// (the types are ones the test fixtures carry and the RCL registry bundles).
// Until the latest-only check the observer context has no node of its own:
// its graph() calls go
// through the session's internal graph node, the context's only node. The
// observer polls until every expected topic, subscription and service is listed,
// then asserts the names, ROS types with their hashes, QoS and owning node, that the
// hidden action topics and services are listed, that the service without a server is
// not, and that the graph node owns no publisher, no subscription and no server. Whether /rosout and /parameter_events
// appear is printed, not asserted. Then the latest-only check runs on real rcl
// (see below), then the publisher context shuts down and the observer polls
// until its topics are gone.
//
// The latest-only check: `graph_pub` publishes 100 sequenced std_msgs/String
// messages at 100 Hz, reliable, to /graph_ns/latest, and a `.latestOnly`
// subscription on a node of the observer context handles each with a 200 ms
// sleep. The delivered sequence numbers must be strictly increasing, end with
// the last message (99), be far fewer than 100, and the publish loop must take
// about a second: a slow handler never throttles the publisher.
//
// CRCL_ZENOH_LOCATOR runs the same gate over .zenoh(locator:) (the zenoh rmw
// variant rejects .rcl), against a router ci-rcl starts.
//
// On success prints "crcl_graph_loopback OK: …" + flush, then exits 0. ci-rcl
// bounds the run with SIGALRM and decides success on the OK line, like the
// other crcl loopbacks.

import Foundation
import SwiftROS2
import SwiftROS2ExampleInterfaces
import SwiftROS2TestFixtures

// Last-resort bound: discovery (15 s) + removal (15 s) budgets plus ASan
// slowdown, under ci-rcl's outer bound.
alarm(120)

func fail(_ reason: String) -> Never {
    print("crcl_graph_loopback FAIL: \(reason)")
    fflush(stdout)
    exit(1)
}

/// Accepts every goal and returns at once; only its topics matter here.
actor GraphFibonacciHandler: ActionServerHandler {
    typealias Action = FibonacciAction

    func handleGoal(_ goal: FibonacciAction.Goal) async -> GoalResponse { .accept }
    func handleCancel(_ handle: ActionGoalHandle<FibonacciAction>) async -> CancelResponse { .accept }
    func execute(_ handle: ActionGoalHandle<FibonacciAction>) async throws -> FibonacciAction.Result {
        FibonacciAction.Result(sequence: [0, 1])
    }
}

// Domain 82: kept apart from the other loopbacks and from every test, so a
// stray process on a shared runner cannot add topics to /graph_ns.
let transport: TransportConfig =
    ProcessInfo.processInfo.environment["CRCL_ZENOH_LOCATOR"].map { .zenoh(locator: $0, domainId: 82) }
    ?? .rcl(domainId: 82)

let publisherContext: ROS2Context
let observer: ROS2Context
do {
    publisherContext = try await ROS2Context(transport: transport)
    observer = try await ROS2Context(transport: transport)
} catch {
    fail("ROS2Context creation threw: \(error)")
}

// Read the graph before anything is published: the first call creates the
// observer's graph node, and an early result may be empty.
do {
    _ = try await observer.graph()
} catch {
    fail("the first graph() threw: \(error)")
}

let node: ROS2Node
let mapPublisher: ROS2Publisher<SwiftROS2TestFixtures.StringMsg>
let scanPublisher: ROS2Publisher<Imu>
let resetServer: ROS2Service<TriggerSrv>
let elsewhereClient: ROS2Client<TriggerSrv>
let commandSubscription: ROS2Subscription<SwiftROS2TestFixtures.StringMsg>
let mapSubscription: ROS2Subscription<SwiftROS2TestFixtures.StringMsg>
do {
    node = try await publisherContext.createNode(name: "graph_pub", namespace: "/graph_ns")
    mapPublisher = try await node.createPublisher(SwiftROS2TestFixtures.StringMsg.self, topic: "map", qos: .latched)
    scanPublisher = try await node.createPublisher(Imu.self, topic: "scan", qos: .sensorData)
    _ = try await node.createActionServer(
        FibonacciAction.self, name: "fibonacci", handler: GraphFibonacciHandler())
    resetServer = try await node.createService(TriggerSrv.self, name: "reset") { _ in
        TriggerSrv.Response(success: true, message: "")
    }
    elsewhereClient = try await node.createClient(TriggerSrv.self, name: "elsewhere")
    // Nothing publishes on `command`.
    commandSubscription = try await node.createSubscription(
        SwiftROS2TestFixtures.StringMsg.self, topic: "command", qos: .sensorData)
    mapSubscription = try await node.createSubscription(
        SwiftROS2TestFixtures.StringMsg.self, topic: "map", qos: .latched)
    try mapPublisher.publish(SwiftROS2TestFixtures.StringMsg(data: "map"))
} catch {
    fail("creating the endpoints threw: \(error)")
}

let mapTopic = "/graph_ns/map"
let scanTopic = "/graph_ns/scan"
let feedbackTopic = "/graph_ns/fibonacci/_action/feedback"
let statusTopic = "/graph_ns/fibonacci/_action/status"
let expectedTopics: Set<String> = [mapTopic, scanTopic, feedbackTopic, statusTopic]

/// What the observer must list of `graph_pub`'s services, apart from its parameter services.
let expectedServices: [ServiceInfo] = [
    ("/graph_ns/fibonacci/_action/cancel_goal", "action_msgs/srv/CancelGoal"),
    ("/graph_ns/fibonacci/_action/get_result", "example_interfaces/action/Fibonacci_GetResult"),
    ("/graph_ns/fibonacci/_action/send_goal", "example_interfaces/action/Fibonacci_SendGoal"),
    ("/graph_ns/reset", TriggerSrv.typeInfo.serviceName),
].map { name, typeName in
    ServiceInfo(name: name, typeName: typeName, servers: [.init(nodeName: "graph_pub", nodeNamespace: "/graph_ns")])
}

/// What it must list of `graph_pub`'s subscriptions.
let expectedSubscribedTopics: [SubscribedTopicInfo] = [
    ("/graph_ns/command", QoSProfile.Reliability.bestEffort, QoSProfile.Durability.volatile),
    (mapTopic, .reliable, .transientLocal),
].map { name, reliability, durability in
    SubscribedTopicInfo(
        name: name, typeName: "std_msgs/msg/String",
        subscribers: [
            EndpointQoS(
                reliability: reliability, durability: durability, nodeName: "graph_pub", nodeNamespace: "/graph_ns",
                typeHash: SwiftROS2TestFixtures.StringMsg.typeInfo.typeHash)
        ])
}

func ours(_ topics: [SubscribedTopicInfo]) -> [SubscribedTopicInfo] {
    topics.filter { topic in topic.subscribers.contains { $0.nodeName == "graph_pub" } }
}

func ours(_ services: [ServiceInfo]) -> [ServiceInfo] {
    services.filter { service in
        service.servers.contains { $0.nodeName == "graph_pub" } && !service.name.hasPrefix("/graph_ns/graph_pub/")
    }
}

func pollGraph(until done: (ROS2Graph) -> Bool, budget: Duration) async -> ROS2Graph? {
    let deadline = ContinuousClock.now + budget
    var last = ROS2Graph(topics: [], subscribedTopics: [], services: [])
    while ContinuousClock.now < deadline {
        do {
            last = try await observer.graph()
        } catch {
            fail("graph() threw while polling: \(error)")
        }
        if done(last) { return last }
        try? await Task.sleep(for: .milliseconds(100))
    }
    print("last graph: \(last)")
    return nil
}

/// The graph_pub publishers the observer has attributed. A publisher listed
/// before its node's discovery record arrived carries the unknown strings, so
/// polling waits for the attribution too.
func attributed(_ graph: [TopicInfo]) -> Set<String> {
    Set(
        graph.filter { info in
            info.publishers.contains { $0.nodeName == "graph_pub" && $0.nodeNamespace == "/graph_ns" }
        }.map(\.name))
}

guard
    let whole = await pollGraph(
        until: {
            attributed($0.topics).isSuperset(of: expectedTopics) && ours($0.services) == expectedServices
                && ours($0.subscribedTopics) == expectedSubscribedTopics
        },
        budget: .seconds(15))
else {
    fail("the observer did not list every topic, subscription and service of graph_pub within 15 s")
}
let graph = whole.topics

func topic(_ name: String) -> TopicInfo {
    guard let info = graph.first(where: { $0.name == name }) else { fail("\(name) is not listed") }
    return info
}

func expect(_ name: String, type: String, _ qos: EndpointQoS) {
    let info = topic(name)
    guard info.typeName == type else { fail("\(name) has type \(info.typeName), expected \(type)") }
    guard info.publishers == [qos] else { fail("\(name) publishers are \(info.publishers), expected [\(qos)]") }
}

expect(
    mapTopic, type: "std_msgs/msg/String",
    EndpointQoS(
        reliability: .reliable, durability: .transientLocal, nodeName: "graph_pub", nodeNamespace: "/graph_ns",
        typeHash: SwiftROS2TestFixtures.StringMsg.typeInfo.typeHash))
expect(
    scanTopic, type: "sensor_msgs/msg/Imu",
    EndpointQoS(
        reliability: .bestEffort, durability: .volatile, nodeName: "graph_pub", nodeNamespace: "/graph_ns",
        typeHash: Imu.typeInfo.typeHash))
// rcl_action's status topic is reliable and transient-local.
expect(
    statusTopic, type: "action_msgs/msg/GoalStatusArray",
    EndpointQoS(
        reliability: .reliable, durability: .transientLocal, nodeName: "graph_pub", nodeNamespace: "/graph_ns",
        typeHash: GoalStatusArray.typeInfo.typeHash))
let feedback = topic(feedbackTopic)
guard feedback.typeName == "example_interfaces/action/Fibonacci_FeedbackMessage" else {
    fail("\(feedbackTopic) has type \(feedback.typeName)")
}
guard feedback.publishers.map(\.nodeName) == ["graph_pub"] else {
    fail("\(feedbackTopic) publishers are \(feedback.publishers)")
}
guard graph == graph.sorted(by: { ($0.name, $0.typeName) < ($1.name, $1.typeName) }) else {
    fail("the graph is not sorted by name and type")
}
guard !graph.contains(where: { $0.publishers.contains { $0.nodeName == "_swift_ros2_graph" } }) else {
    fail("the internal graph node owns a publisher")
}
guard !whole.subscribedTopics.contains(where: { $0.subscribers.contains { $0.nodeName == "_swift_ros2_graph" } }) else {
    fail("the internal graph node owns a subscription")
}
guard !whole.services.contains(where: { $0.servers.contains { $0.nodeName == "_swift_ros2_graph" } }) else {
    fail("the internal graph node owns a server")
}
guard !whole.services.contains(where: { $0.name == "/graph_ns/elsewhere" }) else {
    fail("a service without a server is listed")
}

func owners(_ name: String) -> String {
    guard let info = graph.first(where: { $0.name == name }) else { return "not listed" }
    return info.publishers.map { "\($0.nodeNamespace)|\($0.nodeName)" }.joined(separator: ",")
}
print(
    "graph: \(graph.count) topics, \(whole.subscribedTopics.count) subscribed topics, \(whole.services.count) services; /rosout: \(owners("/rosout")); "
        + "/parameter_events: \(owners("/parameter_events"))")

// MARK: - Latest-only delivery on real rcl

/// Sequence numbers recorded by the slow handler, which runs on the
/// subscription's delivery queue while the main task reads them.
final class DeliveredSequences: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int] = []

    func record(_ value: Int) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    var snapshot: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

let messageCount = 100
let publishPeriod: Duration = .milliseconds(10)  // 100 Hz
let handlerSleep: TimeInterval = 0.2
let latestQoS = QoSProfile(reliability: .reliable, durability: .volatile, history: .keepLast(10))
let delivered = DeliveredSequences()
let latestPublisher: ROS2Publisher<SwiftROS2TestFixtures.StringMsg>
let latestSubscription: ROS2Subscription<SwiftROS2TestFixtures.StringMsg>
do {
    let subscriberNode = try await observer.createNode(name: "latest_sub", namespace: "/graph_ns")
    latestSubscription = try await subscriberNode.createSubscription(
        SwiftROS2TestFixtures.StringMsg.self, topic: "latest", qos: latestQoS, delivery: .latestOnly
    ) { message in
        if let sequence = Int(message.data) { delivered.record(sequence) }
        Thread.sleep(forTimeInterval: handlerSleep)
    }
    latestPublisher = try await node.createPublisher(
        SwiftROS2TestFixtures.StringMsg.self, topic: "latest", qos: latestQoS)
} catch {
    fail("creating the latest-only publisher and subscription threw: \(error)")
}

// Publish only once the reader has matched, so that no early message is lost to
// discovery: the check is about the slow handler, not about discovery.
let matchDeadline = ContinuousClock.now + .seconds(15)
while !latestPublisher.hasMatchedSubscriptions {
    guard ContinuousClock.now < matchDeadline else {
        fail("the latest-only subscription did not match within 15 s")
    }
    try? await Task.sleep(for: .milliseconds(50))
}

let publishStart = ContinuousClock.now
for sequence in 0..<messageCount {
    do {
        try latestPublisher.publish(SwiftROS2TestFixtures.StringMsg(data: String(sequence)))
    } catch {
        fail("publishing sequence \(sequence) threw: \(error)")
    }
    // Pace against absolute deadlines so that the loop's drift does not add up.
    try? await Task.sleep(until: publishStart + publishPeriod * (sequence + 1), clock: .continuous)
}
let publishElapsed = ContinuousClock.now - publishStart

// The last message is delivered after the handler that is running finishes.
let lastDeadline = ContinuousClock.now + .seconds(10)
while delivered.snapshot.last != messageCount - 1, ContinuousClock.now < lastDeadline {
    try? await Task.sleep(for: .milliseconds(50))
}
// Let the handler for the last message finish its sleep, then read once more: a
// late extra delivery would show up as a non-increasing or duplicate sequence.
try? await Task.sleep(for: .milliseconds(Int(handlerSleep * 1000) + 100))
let sequences = delivered.snapshot

let publishSeconds = Double(publishElapsed.components.seconds) + Double(publishElapsed.components.attoseconds) / 1e18
print(
    "latest-only: delivered \(sequences.count) of \(messageCount): \(sequences); "
        + "publish loop \(String(format: "%.3f", publishSeconds)) s")
guard zip(sequences, sequences.dropFirst()).allSatisfy({ $0 < $1 }) else {
    fail("the delivered sequence numbers are not strictly increasing: \(sequences)")
}
guard sequences.last == messageCount - 1 else {
    fail("the last message (\(messageCount - 1)) was not delivered: \(sequences)")
}
guard sequences.count <= 20 else {
    fail("\(sequences.count) of \(messageCount) messages were delivered, expected far fewer: \(sequences)")
}
guard publishSeconds < 2.0 else {
    fail("the publish loop took \(publishSeconds) s, the slow handler throttled the publisher")
}
latestSubscription.cancel()

withExtendedLifetime(
    (mapPublisher, scanPublisher, latestPublisher, resetServer, elsewhereClient, commandSubscription, mapSubscription)
) {}
await publisherContext.shutdown()

// Every name, attributed or not: a closed context disposes its endpoints.
guard
    await pollGraph(
        until: {
            Set($0.topics.map(\.name)).isDisjoint(with: expectedTopics) && ours($0.services).isEmpty
                && ours($0.subscribedTopics).isEmpty
        },
        budget: .seconds(15)) != nil
else {
    fail("graph_pub's topics, subscriptions or services were still listed 15 s after its context shut down")
}

print(
    "crcl_graph_loopback OK: \(expectedTopics.count) topics and "
        + "\(expectedSubscribedTopics.count) subscriptions with QoS and node, \(expectedServices.count) services, "
        + "removed after shutdown; "
        + "latest-only delivered \(sequences.count) of \(messageCount), last \(sequences.last ?? -1), "
        + "publish loop \(String(format: "%.2f", publishSeconds)) s")
fflush(stdout)

// Best-effort teardown after the OK line, as in the other crcl loopbacks.
await observer.shutdown()
exit(0)
