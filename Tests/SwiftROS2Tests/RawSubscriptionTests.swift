import Foundation
import SwiftROS2CDR
import SwiftROS2TestFixtures
import SwiftROS2TestSupport
import SwiftROS2Transport
import XCTest

@testable import SwiftROS2

/// `createRawSubscription`, driven through `MockTransportSession`: the test calls the mock
/// subscriber's handler as the transport's receive thread would.
final class RawSubscriptionTests: XCTestCase {
    private func makeNode() async throws -> (ROS2Node, MockTransportSession) {
        let session = MockTransportSession()
        let context = try await ROS2Context(
            transport: .zenoh(locator: "tcp/mock:7447"), distro: .jazzy, session: session)
        let node = try await context.createNode(
            name: "tool", namespace: "/ns", options: ROS2NodeOptions(startParameterServices: false))
        return (node, session)
    }

    func testDeliversTheBytesUnchangedWithTheTimeTheyArrived() async throws {
        let (node, session) = try await makeNode()
        let received = Box<[ROS2RawMessage]>([])
        let subscription = try await node.createRawSubscription(
            topic: "status", typeName: "nav2_msgs/msg/BehaviorTreeLog", qos: .latched
        ) { received.append($0) }
        XCTAssertEqual(subscription.topic, "/ns/status")
        XCTAssertEqual(subscription.typeName, "nav2_msgs/msg/BehaviorTreeLog")
        let transport = try XCTUnwrap(session.subscribers.last)
        XCTAssertEqual(transport.topic, "/ns/status")
        XCTAssertEqual(transport.typeName, "nav2_msgs/msg/BehaviorTreeLog")
        XCTAssertNil(transport.typeHash)
        XCTAssertEqual(transport.qos.durability, .transientLocal)

        // Bytes of no known type, and too few to decode as anything.
        let payloads = [Data([0, 1, 0, 0, 7]), Data([0, 1]), Data()]
        let before = ContinuousClock.now
        for payload in payloads { transport.handler(payload, 0) }
        let after = ContinuousClock.now
        XCTAssertEqual(received.value.map(\.data), payloads)
        XCTAssertEqual(received.value.map(\.size), [5, 2, 0])
        XCTAssertEqual(received.value.map(\.distro), [.jazzy, .jazzy, .jazzy])
        let times = received.value.map(\.receivedAt)
        XCTAssertTrue(before <= times[0] && times[0] <= times[1] && times[1] <= times[2] && times[2] <= after)
    }

    /// A sender that gives no time is nil, not 1970.
    func testTheTimeTheSenderGave() async throws {
        let (node, session) = try await makeNode()
        let received = Box<[ROS2RawMessage]>([])
        _ = try await node.createRawSubscription(topic: "a", typeName: "pkg/msg/A") { received.append($0) }
        let transport = try XCTUnwrap(session.subscribers.last)
        for time in [1_767_225_600_123_456_789, 0] as [UInt64] { transport.handler(Data([1]), time) }
        XCTAssertEqual(received.value.map(\.sourceTimestamp), [1_767_225_600_123_456_789, nil])
        XCTAssertNil(ROS2RawMessage(data: Data(), receivedAt: .now, distro: .jazzy).sourceTimestamp)
    }

    func testDecodesWhatATypedSubscriptionDecodes() async throws {
        let (node, session) = try await makeNode()
        let raw = Box<[ROS2RawMessage]>([])
        let typed = Box<[SeqMsg]>([])
        _ = try await node.createRawSubscription(topic: "seq", typeName: SeqMsg.typeInfo.typeName) { raw.append($0) }
        _ = try await node.createSubscription(SeqMsg.self, topic: "seq", qos: .sensorData, delivery: .stream) {
            typed.append($0)
        }
        let message = SeqMsg(tag: UUID().uuidString, seq: 42)
        for subscriber in session.subscribers { subscriber.handler(message.cdr, 0) }
        XCTAssertEqual(typed.value, [message])
        XCTAssertEqual(try raw.value.map { try $0.decode(as: SeqMsg.self) }, [message])

        let cut = ROS2RawMessage(data: message.cdr.dropLast(8), receivedAt: .now, distro: .jazzy)
        XCTAssertThrowsError(try cut.decode(as: SeqMsg.self)) { XCTAssertTrue($0 is CDRDecodingError, "\($0)") }
    }

    /// `decode(as:)` reads the schema of the context's distribution: the fixture `Plan` has one
    /// field more from Lyrical on.
    func testDecodesWithTheSchemaOfTheContextsDistribution() async throws {
        for distro in ROS2Distro.allCases {
            let session = MockTransportSession()
            let context = try await ROS2Context(
                transport: .zenoh(locator: "tcp/mock:7447"), distro: distro, session: session)
            let node = try await context.createNode(
                name: "tool", options: ROS2NodeOptions(startParameterServices: false))
            let received = Box<[ROS2RawMessage]>([])
            _ = try await node.createRawSubscription(topic: "plan", typeName: Plan.typeInfo.typeName) {
                received.append($0)
            }
            session.subscribers.last?.handler(Data(DistroFixture.planBytes(distro)), 0)
            let plan = try XCTUnwrap(received.value.first, "\(distro)").decode(as: Plan.self)
            XCTAssertEqual(plan.speed, 1.5, "\(distro)")
            XCTAssertEqual(plan.smoothness, DistroFixture.hasSmoothness(distro) ? -2.25 : 0, "\(distro)")
        }
    }

    /// A hash goes to the transport, except on Humble, which has none.
    func testTheTypeHashReachesTheTransport() async throws {
        for (distro, expected) in [(ROS2Distro.jazzy, "RIHS01_abc"), (.humble, nil)] as [(ROS2Distro, String?)] {
            let session = MockTransportSession()
            let context = try await ROS2Context(
                transport: .zenoh(locator: "tcp/mock:7447"), distro: distro, session: session)
            let node = try await context.createNode(
                name: "tool", options: ROS2NodeOptions(startParameterServices: false))
            _ = try await node.createRawSubscription(
                topic: "/a", typeName: "pkg/msg/A", typeHash: "RIHS01_abc"
            ) { _ in }
            XCTAssertEqual(session.subscribers.last?.typeHash, expected, "\(distro)")
        }
    }

    func testCancelStopsDeliveryAndClosesTheTransportSubscriber() async throws {
        let (node, session) = try await makeNode()
        let count = Box(0)
        let subscription = try await node.createRawSubscription(topic: "a", typeName: "pkg/msg/A") { _ in
            count.mutate { $0 += 1 }
        }
        let transport = try XCTUnwrap(session.subscribers.last)
        transport.handler(Data([1]), 0)
        subscription.cancel()
        XCTAssertFalse(transport.isActive)
        transport.handler(Data([2]), 0)
        XCTAssertEqual(count.value, 1)
        subscription.cancel()
    }

    func testTheNodeKeepsItsRawSubscriptionsAndClosesThemWhenItIsDestroyed() async throws {
        let (node, session) = try await makeNode()
        let count = Box(0)
        // The result is dropped: the node keeps the subscription, as it keeps a typed one.
        _ = try await node.createRawSubscription(topic: "a", typeName: "pkg/msg/A") { _ in count.mutate { $0 += 1 } }
        let transport = try XCTUnwrap(session.subscribers.last)
        transport.handler(Data([1]), 0)
        XCTAssertEqual(count.value, 1)
        await node.destroy()
        XCTAssertFalse(transport.isActive)
        transport.handler(Data([2]), 0)
        XCTAssertEqual(count.value, 1)
    }
}
