import Foundation
import SwiftROS2TestSupport
import XCTest

@testable import SwiftROS2Transport

/// A session lets go of an entity that has closed, and closes the ones still open itself.
final class ClosedEntityTests: XCTestCase {
    private let hashes = ActionRoleTypeHashes(
        sendGoalRequest: nil, sendGoalResponse: nil, cancelGoalRequest: nil, cancelGoalResponse: nil,
        getResultRequest: nil, getResultResponse: nil, feedbackMessage: nil, statusArray: nil)
    private let handlers = TransportActionServerHandlers(
        onSendGoal: { _, _ in (true, 0, 0) }, onCancelGoal: { _ in Data() },
        onGetResult: { _ in GetResultAck(status: 4, resultCDR: Data()) })

    private struct Entity {
        let kind: String
        let isActive: () -> Bool
        let close: () throws -> Void
    }

    /// One entity of each kind.
    private func makeOneOfEachKind(
        _ session: any TransportSession, _ suffix: String
    ) throws -> [Entity] {
        let string = "std_msgs/msg/String"
        let trigger = "std_srvs/srv/Trigger"
        let fibonacci = "example_interfaces/action/Fibonacci"
        let publisher = try session.createPublisher(
            topic: "/publisher\(suffix)", typeName: string, typeHash: nil, qos: .default)
        let subscriber = try session.createSubscriber(
            topic: "/subscriber\(suffix)", typeName: string, typeHash: nil, qos: .default
        ) { _, _ in }
        let server = try session.createServiceServer(
            name: "/server\(suffix)", serviceTypeName: trigger, requestTypeHash: nil, responseTypeHash: nil,
            qos: .default
        ) { $0 }
        let client = try session.createServiceClient(
            name: "/client\(suffix)", serviceTypeName: trigger, requestTypeHash: nil, responseTypeHash: nil,
            qos: .default)
        let actionServer = try session.createActionServer(
            name: "/action_server\(suffix)", actionTypeName: fibonacci, roleTypeHashes: hashes, qos: .default,
            handlers: handlers)
        let actionClient = try session.createActionClient(
            name: "/action_client\(suffix)", actionTypeName: fibonacci, roleTypeHashes: hashes, qos: .default)
        return [
            Entity(kind: "publisher", isActive: { publisher.isActive }, close: publisher.close),
            Entity(kind: "subscriber", isActive: { subscriber.isActive }, close: subscriber.close),
            Entity(kind: "service server", isActive: { server.isActive }, close: server.close),
            Entity(kind: "service client", isActive: { client.isActive }, close: client.close),
            Entity(kind: "action server", isActive: { actionServer.isActive }, close: actionServer.close),
            Entity(kind: "action client", isActive: { actionClient.isActive }, close: actionClient.close),
        ]
    }

    /// Closes one entity of each kind while the session stays open, and leaves one of each open.
    /// The session has to hold the second set only: `counts` reads its lists.
    private func checkClosedEntitiesLeave<Session: TransportSession>(
        _ session: Session, counts: (Session) -> [Int], held: [Int], file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let closing = try makeOneOfEachKind(session, "_a")
        let open = try makeOneOfEachKind(session, "_b")
        XCTAssertEqual(counts(session), held.map { $0 * 2 }, file: file, line: line)
        for entity in closing { try entity.close() }
        XCTAssertEqual(counts(session), held, file: file, line: line)
        for entity in closing { try entity.close() }
        XCTAssertEqual(counts(session), held, "a second close", file: file, line: line)

        try session.close()

        XCTAssertEqual(counts(session), held.map { _ in 0 }, file: file, line: line)
        for entity in open {
            XCTAssertFalse(entity.isActive(), "the session left a \(entity.kind) open", file: file, line: line)
        }
    }

    func testClosedEntitiesLeaveAnRclSession() async throws {
        let session = RclTransportSession(client: MockRclClient())
        try await session.open(config: .rcl(domainId: 0))
        try session.registerNode(name: "n", namespace: "/")
        try checkClosedEntitiesLeave(
            session,
            counts: {
                [
                    $0.publishers.count, $0.subscribers.count, $0.serviceServers.count, $0.serviceClients.count,
                    $0.actionServers.count, $0.actionClients.count,
                ]
            }, held: [1, 1, 1, 1, 1, 1])
    }

    func testClosedEntitiesLeaveADDSSession() async throws {
        let session = DDSTransportSession(client: MockDDSClient())
        try await session.open(config: .ddsMulticast(domainId: 0))
        try checkClosedEntitiesLeave(
            session,
            counts: {
                [
                    $0.publishers.count, $0.subscribers.count, $0.serviceServers.count, $0.serviceClients.count,
                    $0.actionServers.count, $0.actionClients.count,
                ]
            }, held: [1, 1, 1, 1, 1, 1])
    }

    /// A wire Zenoh session keeps no list of its subscribers: the node closes them.
    func testClosedEntitiesLeaveAZenohSession() async throws {
        let session = ZenohTransportSession(client: MockZenohClient())
        try await session.open(config: .zenoh(locator: "tcp/127.0.0.1:7447", domainId: 0))
        let closing = try makeOneOfEachKind(session, "_a")
        let counts = {
            [
                session.publishers.count, session.serviceServers.count, session.serviceClients.count,
                session.actionServers.count, session.actionClients.count,
            ]
        }
        let open = try makeOneOfEachKind(session, "_b")
        XCTAssertEqual(counts(), [2, 2, 2, 2, 2])
        for entity in closing { try entity.close() }
        XCTAssertEqual(counts(), [1, 1, 1, 1, 1])

        try session.close()

        XCTAssertEqual(counts(), [0, 0, 0, 0, 0])
        for entity in open where entity.kind != "subscriber" {
            XCTAssertFalse(entity.isActive(), "the session left a \(entity.kind) open")
        }
    }

    /// The wire DDS session takes one publisher per topic: a closed one frees the topic.
    func testAClosedDDSPublisherFreesItsTopic() async throws {
        let session = DDSTransportSession(client: MockDDSClient())
        try await session.open(config: .ddsMulticast(domainId: 0))
        defer { try? session.close() }
        func make() throws -> any TransportPublisher {
            try session.createPublisher(topic: "/x", typeName: "std_msgs/msg/String", typeHash: nil, qos: .default)
        }
        let first = try make()
        XCTAssertThrowsError(try make())
        try first.close()
        let second = try make()
        try first.close()
        XCTAssertThrowsError(try make(), "a second close of the first took the second off the list")
        XCTAssertTrue(second.isActive)
    }

    /// Wire Zenoh takes several publishers on one topic, and the list holds the newest.
    func testAnOlderZenohPublisherLeavesTheNewerOneOnTheList() async throws {
        let session = ZenohTransportSession(client: MockZenohClient())
        try await session.open(config: .zenoh(locator: "tcp/127.0.0.1:7447", domainId: 0))
        func make() throws -> any TransportPublisher {
            try session.createPublisher(topic: "/x", typeName: "std_msgs/msg/String", typeHash: nil, qos: .default)
        }
        let first = try make()
        let second = try make()
        try first.close()
        try session.close()
        XCTAssertFalse(second.isActive, "the session no longer knew the newer publisher")
    }

    // MARK: - EntityMembership

    func testAMembershipEndsOnce() {
        let left = Locked(wrappedValue: 0)
        let membership = EntityMembership()
        membership.join { left.wrappedValue += 1 }
        XCTAssertEqual(left.wrappedValue, 0)
        membership.end()
        membership.end()
        XCTAssertEqual(left.wrappedValue, 1)
    }

    /// An entity can close before its owner has put it on the list: another thread closes it.
    func testAMembershipThatEndedBeforeItBeganEndsAtOnce() {
        let left = Locked(wrappedValue: 0)
        let membership = EntityMembership()
        membership.end()
        XCTAssertEqual(left.wrappedValue, 0)
        membership.join { left.wrappedValue += 1 }
        XCTAssertEqual(left.wrappedValue, 1)
    }
}
