import SwiftROS2ExampleInterfaces
import SwiftROS2Messages
import SwiftROS2Transport
import XCTest

@testable import SwiftROS2

/// A node keeps its entities so that they live without a reference of the app, and lets go of the
/// ones the app has cancelled.
final class CancelledEntityTests: XCTestCase {
    private let config = TransportConfig.zenoh(locator: "tcp/mock:7447")

    private func makeNode() async throws -> (ROS2Node, GatedTeardownSession) {
        let session = GatedTeardownSession()
        let context = try await ROS2Context(transport: config, session: session)
        let node = try await context.createNode(
            name: "n", namespace: "/t", options: ROS2NodeOptions(startParameterServices: false))
        return (node, session)
    }

    /// Everything a node makes that the app can cancel, each by the name in the teardown log.
    private let kinds: [(event: String, make: (ROS2Node) async throws -> (any NodeEntity, () -> Void))] = [
        (
            "subscriber.close /t/stream",
            { node in
                let made = try await node.createSubscription(StringMsg.self, topic: "stream")
                return (made, made.cancel)
            }
        ),
        (
            "subscriber.close /t/latest",
            { node in
                let made = try await node.createSubscription(
                    StringMsg.self, topic: "latest", qos: .default, delivery: .latestOnly
                ) { _ in }
                return (made, made.cancel)
            }
        ),
        (
            "subscriber.close /t/raw",
            { node in
                let made = try await node.createRawSubscription(topic: "raw", typeName: "std_msgs/msg/String") { _ in }
                return (made, made.cancel)
            }
        ),
        (
            "service.close /t/service",
            { node in
                let made = try await node.createService(TriggerSrv.self, name: "service") { _ in
                    TriggerSrv.Response(success: true, message: "")
                }
                return (made, made.cancel)
            }
        ),
        (
            "client.close /t/client",
            { node in
                let made = try await node.createClient(TriggerSrv.self, name: "client")
                return (made, made.cancel)
            }
        ),
        (
            "client.close /t/raw_client",
            { node in
                let made = try await node.createRawClient(
                    name: "raw_client", typeName: "std_srvs/srv/Trigger", typeHash: nil)
                return (made, made.cancel)
            }
        ),
        (
            "actionServer.close /t/action_server",
            { node in
                let made = try await node.createActionServer(
                    FibonacciAction.self, name: "action_server", handler: _AcceptingHandler())
                return (made, made.cancel)
            }
        ),
        (
            "actionClient.close /t/action_client",
            { node in
                let made = try await node.createActionClient(FibonacciAction.self, name: "action_client")
                return (made, made.cancel)
            }
        ),
    ]

    func testACancelledEntityIsReleased() async throws {
        let (node, session) = try await makeNode()
        for (event, make) in kinds {
            weak var entity: (any NodeEntity)?
            do {
                let (made, cancel) = try await make(node)
                entity = made
                cancel()
            }
            XCTAssertNil(entity, "the node still holds the entity of \(event)")
            XCTAssertEqual(session.log.events.last, event)
        }
    }

    func testAnOpenEntityLivesWithoutAReference() async throws {
        let (node, session) = try await makeNode()
        for (event, make) in kinds {
            weak var entity: (any NodeEntity)?
            do { entity = try await make(node).0 }
            XCTAssertNotNil(entity, "the node let go of the open entity of \(event)")
        }
        XCTAssertEqual(session.log.events, [])
        await node.destroy()
    }

    func testDestroyClosesTheOpenEntitiesInOrderAndNotTheCancelledOnesAgain() async throws {
        let (node, session) = try await makeNode()
        _ = try await node.createSubscription(StringMsg.self, topic: "first")
        let second = try await node.createSubscription(StringMsg.self, topic: "second")
        _ = try await node.createSubscription(StringMsg.self, topic: "third")
        let client = try await node.createClient(TriggerSrv.self, name: "client")
        _ = try await node.createPublisher(StringMsg.self, topic: "publisher")
        second.cancel()
        client.cancel()
        let cancelled = ["subscriber.close /t/second", "client.close /t/client"]
        XCTAssertEqual(session.log.events, cancelled)

        await node.destroy()

        XCTAssertEqual(
            session.log.events,
            cancelled + [
                "publisher.close /t/publisher", "subscriber.close /t/first", "subscriber.close /t/third",
                "unregister n",
            ])
    }

    func testEntitiesMadeAndCancelledAtTheSameTimeAllLeave() async throws {
        let (node, session) = try await makeNode()
        _ = try await node.createSubscription(StringMsg.self, topic: "kept")
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<200 {
                group.addTask {
                    try await node.createSubscription(StringMsg.self, topic: "s\(index)").cancel()
                }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(session.log.events.count, 200)

        await node.destroy()

        XCTAssertEqual(session.log.events.suffix(2), ["subscriber.close /t/kept", "unregister n"])
        XCTAssertEqual(session.log.events.count, 202)
    }
}
