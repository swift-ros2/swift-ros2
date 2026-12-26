import Foundation
import SwiftROS2
import SwiftROS2ExampleInterfaces
import SwiftROS2Messages
import SwiftROS2TestSupport
import XCTest

/// `ROS2Context.graph()` and `topicGraph()` over wire Zenoh through a real router: a second
/// context sees the first context's publishers, with their QoS, node and ROS type, and its
/// service servers, including an action server's hidden topics and services.
///
/// Requires `ZENOH_ROUTER` (for example `tcp/127.0.0.1:7447`). Skips otherwise. Runs on
/// domain 73, which no other test uses, so the graph holds only this test's endpoints.
final class ZenohTopicGraphIntegrationTests: XCTestCase {
    private static let domainId = 73

    private actor IdleFibonacciServer: ActionServerHandler {
        typealias Action = FibonacciAction
        func handleGoal(_ goal: FibonacciAction.Goal) async -> GoalResponse { .reject }
        func handleCancel(_ handle: ActionGoalHandle<FibonacciAction>) async -> CancelResponse { .reject }
        func execute(_ handle: ActionGoalHandle<FibonacciAction>) async throws -> FibonacciAction.Result {
            FibonacciAction.Result(sequence: [])
        }
    }

    func testSecondContextSeesPublishersAndServersWithNodeAndType() async throws {
        guard let router = ProcessInfo.processInfo.environment["ZENOH_ROUTER"], !router.isEmpty else {
            throw XCTSkip("Set ZENOH_ROUTER to run this test (for example tcp/127.0.0.1:7447)")
        }
        let transport = TransportConfig.zenoh(locator: router, domainId: Self.domainId)
        let pubCtx = try await ROS2Context(transport: transport, distro: .jazzy)
        let observerCtx = try await ROS2Context(transport: transport, distro: .jazzy)
        let node = try await pubCtx.createNode(
            name: "pub_node", namespace: "/gt", options: ROS2NodeOptions(startParameterServices: false))

        let reliable = try await node.createPublisher(StringMsg.self, topic: "chatter", qos: .reliableSensor)
        let latched = try await node.createPublisher(GoalStatusArray.self, topic: "status_latched", qos: .latched)
        let bestEffort = try await node.createPublisher(StringMsg.self, topic: "chatter_be")
        let server = try await node.createActionServer(
            FibonacciAction.self, name: "fibonacci", handler: IdleFibonacciServer())
        let reset = try await node.createService(TriggerSrv.self, name: "reset") { _ in
            TriggerSrv.Response(success: true, message: "")
        }
        // A client is no server: its service is not listed.
        let client = try await node.createClient(TriggerSrv.self, name: "elsewhere")
        // Nothing publishes on it, and it is listed all the same.
        let command = try await node.createSubscription(StringMsg.self, topic: "command", qos: .reliableSensor)
        let actionClient = try await node.createActionClient(FibonacciAction.self, name: "fibonacci")

        let string = StringMsg.typeInfo.typeHash
        let status = GoalStatusArray.typeInfo.typeHash
        let feedback = FibonacciAction.typeInfo.feedbackMessageTypeHash
        for hash in [string, status, feedback] { XCTAssertNotNil(hash) }
        func endpoint(
            _ reliability: QoSProfile.Reliability, _ durability: QoSProfile.Durability, _ typeHash: String?
        ) -> [EndpointQoS] {
            [
                EndpointQoS(
                    reliability: reliability, durability: durability, nodeName: "pub_node", nodeNamespace: "/gt",
                    typeHash: typeHash)
            ]
        }
        let expected = [
            TopicInfo(
                name: "/gt/chatter", typeName: StringMsg.typeInfo.typeName,
                publishers: endpoint(.reliable, .volatile, string)),
            TopicInfo(
                name: "/gt/chatter_be", typeName: StringMsg.typeInfo.typeName,
                publishers: endpoint(.bestEffort, .volatile, string)),
            TopicInfo(
                name: "/gt/fibonacci/_action/feedback", typeName: "example_interfaces/action/Fibonacci_FeedbackMessage",
                publishers: endpoint(.reliable, .volatile, feedback)),
            TopicInfo(
                name: "/gt/fibonacci/_action/status", typeName: "action_msgs/msg/GoalStatusArray",
                publishers: endpoint(.reliable, .transientLocal, status)),
            TopicInfo(
                name: "/gt/status_latched", typeName: "action_msgs/msg/GoalStatusArray",
                publishers: endpoint(.reliable, .transientLocal, status)),
        ]

        func service(_ name: String, _ typeName: String, _ typeHash: String?) -> ServiceInfo {
            XCTAssertNotNil(typeHash, name)
            return ServiceInfo(
                name: name, typeName: typeName,
                servers: [.init(nodeName: "pub_node", nodeNamespace: "/gt", typeHash: typeHash)])
        }
        func subscribed(
            _ name: String, _ typeName: String, _ typeHash: String?, _ durability: QoSProfile.Durability = .volatile
        ) -> SubscribedTopicInfo {
            SubscribedTopicInfo(
                name: name, typeName: typeName, subscribers: endpoint(.reliable, durability, typeHash))
        }
        let expectedGraph = ROS2Graph(
            topics: expected,
            subscribedTopics: [
                subscribed("/gt/command", StringMsg.typeInfo.typeName, string),
                subscribed(
                    "/gt/fibonacci/_action/feedback", "example_interfaces/action/Fibonacci_FeedbackMessage", feedback),
                subscribed("/gt/fibonacci/_action/status", "action_msgs/msg/GoalStatusArray", status, .transientLocal),
            ],
            services: [
                service(
                    "/gt/fibonacci/_action/cancel_goal", "action_msgs/srv/CancelGoal",
                    CancelGoalSrv.typeInfo.serviceTypeHash),
                service(
                    "/gt/fibonacci/_action/get_result", "example_interfaces/action/Fibonacci_GetResult",
                    FibonacciAction.typeInfo.getResultServiceTypeHash),
                service(
                    "/gt/fibonacci/_action/send_goal", "example_interfaces/action/Fibonacci_SendGoal",
                    FibonacciAction.typeInfo.sendGoalServiceTypeHash),
                service("/gt/reset", TriggerSrv.typeInfo.serviceName, TriggerSrv.typeInfo.serviceTypeHash),
            ])

        // The router learns the tokens asynchronously: poll.
        var seen = ROS2Graph(topics: [], subscribedTopics: [], services: [])
        await waitUntil("the observer's graph lists every endpoint") {
            seen = (try? await observerCtx.graph()) ?? seen
            return seen == expectedGraph
        }
        XCTAssertEqual(seen, expectedGraph)
        let topics = try await observerCtx.topicGraph()
        XCTAssertEqual(topics, expected)

        // The publishing context lists its own endpoints too.
        let own = try await pubCtx.topicGraph()
        XCTAssertEqual(own, expected)
        let ownGraph = try await pubCtx.graph()
        XCTAssertEqual(ownGraph, expectedGraph)

        // A shut-down context's endpoints leave the graph; its own calls fail.
        _ = (reliable, latched, bestEffort, server, reset, client, command, actionClient)
        await pubCtx.shutdown()
        await waitUntil("the endpoints leave the graph") {
            ((try? await observerCtx.graph()) ?? expectedGraph)
                == ROS2Graph(topics: [], subscribedTopics: [], services: [])
        }
        do {
            _ = try await pubCtx.topicGraph()
            XCTFail("expected notConnected after shutdown")
        } catch TransportError.notConnected {}
        do {
            _ = try await pubCtx.graph()
            XCTFail("expected notConnected after shutdown")
        } catch TransportError.notConnected {}
        await observerCtx.shutdown()
    }
}
