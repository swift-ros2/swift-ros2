import Foundation
import SwiftROS2TestSupport
import XCTest

@testable import SwiftROS2DDS

/// `DDSClient.discoverySnapshot()` against the real CycloneDDS: the builtin
/// `DCPSPublication`, `DCPSSubscription` and `DCPSParticipant` readers behind the graph.
///
/// Domain 80 is used only by the DDSClient tests (these and DDSClientSmokeTests); it is
/// at or below 101, so its fixed UDP ports stay out of the range Windows reserves.
final class DDSClientDiscoveryTests: XCTestCase {
    private static let domainId: Int32 = 80
    private static let type = "std_msgs::msg::dds_::String_"

    func testSnapshotWithoutSessionThrowsNotConnected() {
        XCTAssertThrowsError(try DDSClient().discoverySnapshot()) { error in
            guard case DDSError.notConnected = error else {
                return XCTFail("Expected .notConnected, got \(error)")
            }
        }
    }

    func testSnapshotListsLocalWritersWithGUIDsAndQoS() async throws {
        let client = DDSClient()
        try client.createSession(domainId: Self.domainId, discoveryConfig: DDSBridgeDiscoveryConfig(mode: .multicast))
        defer { try? client.destroySession() }
        let participant = try XCTUnwrap(client.participantGUID())

        let latchedTopic = "rt/swift_ros2_snapshot_test/latched"
        let bestEffortTopic = "rt/swift_ros2_snapshot_test/best_effort"
        let latched = try client.createRawWriter(
            topicName: latchedTopic, typeName: Self.type,
            qos: DDSBridgeQoSConfig(reliability: .reliable, durability: .transientLocal, historyDepth: 1),
            userData: "typehash=RIHS01_11;")
        let bestEffort = try client.createRawWriter(
            topicName: bestEffortTopic, typeName: Self.type, qos: DDSBridgeQoSConfig(), userData: nil)
        let latchedGUID = try XCTUnwrap(client.writerGUID(latched))
        let bestEffortGUID = try XCTUnwrap(client.writerGUID(bestEffort))

        // Local endpoints are listed at once; the first call creates the builtin readers.
        let snapshot = try client.discoverySnapshot()
        let byGUID = Dictionary(snapshot.publications.map { ($0.endpointGUID, $0) }) { first, _ in first }
        XCTAssertEqual(
            byGUID[latchedGUID],
            DDSDiscoveredEndpoint(
                endpointGUID: latchedGUID, participantGUID: participant, topicName: latchedTopic,
                typeName: Self.type, reliability: .reliable, durability: .transientLocal,
                userData: Array("typehash=RIHS01_11;".utf8)))
        XCTAssertEqual(
            byGUID[bestEffortGUID],
            DDSDiscoveredEndpoint(
                endpointGUID: bestEffortGUID, participantGUID: participant, topicName: bestEffortTopic,
                typeName: Self.type, reliability: .bestEffort, durability: .volatile))
        XCTAssertTrue(snapshot.participantGUIDs.contains(participant))

        // A destroyed writer leaves the next snapshot.
        client.destroyWriter(bestEffort)
        let after = try client.discoverySnapshot()
        XCTAssertFalse(after.publications.contains { $0.endpointGUID == bestEffortGUID })
        XCTAssertTrue(after.publications.contains { $0.endpointGUID == latchedGUID })
        client.destroyWriter(latched)
    }

    func testSnapshotListsLocalReadersWithGUIDsAndQoS() throws {
        let client = DDSClient()
        try client.createSession(domainId: Self.domainId, discoveryConfig: DDSBridgeDiscoveryConfig(mode: .multicast))
        defer { try? client.destroySession() }
        let participant = try XCTUnwrap(client.participantGUID())

        func reader(_ topic: String, _ qos: DDSBridgeQoSConfig) throws -> any DDSReaderHandle {
            try client.createRawReader(
                topicName: topic, typeName: Self.type, qos: qos, userData: nil, handler: { _, _ in })
        }
        let latchedTopic = "rt/swift_ros2_snapshot_test/latched_reader"
        let bestEffortTopic = "rt/swift_ros2_snapshot_test/best_effort_reader"
        let latched = try reader(
            latchedTopic, DDSBridgeQoSConfig(reliability: .reliable, durability: .transientLocal, historyDepth: 1))
        let bestEffort = try reader(bestEffortTopic, DDSBridgeQoSConfig())
        let latchedGUID = try XCTUnwrap(client.readerGUID(latched))
        let bestEffortGUID = try XCTUnwrap(client.readerGUID(bestEffort))

        let snapshot = try client.discoverySnapshot()
        let byGUID = Dictionary(snapshot.subscriptions.map { ($0.endpointGUID, $0) }) { first, _ in first }
        XCTAssertEqual(
            byGUID[latchedGUID],
            DDSDiscoveredEndpoint(
                endpointGUID: latchedGUID, participantGUID: participant, topicName: latchedTopic,
                typeName: Self.type, reliability: .reliable, durability: .transientLocal))
        XCTAssertEqual(
            byGUID[bestEffortGUID],
            DDSDiscoveredEndpoint(
                endpointGUID: bestEffortGUID, participantGUID: participant, topicName: bestEffortTopic,
                typeName: Self.type, reliability: .bestEffort, durability: .volatile))
        // A reader is in one list only.
        XCTAssertFalse(snapshot.publications.contains { [latchedGUID, bestEffortGUID].contains($0.endpointGUID) })

        // A destroyed reader leaves the next snapshot.
        client.destroyReader(bestEffort)
        let after = try client.discoverySnapshot().subscriptions.map(\.endpointGUID)
        XCTAssertFalse(after.contains(bestEffortGUID))
        XCTAssertTrue(after.contains(latchedGUID))
        client.destroyReader(latched)
    }

    /// More writers than the first read batch holds: the read grows its buffers and
    /// later reads and takes keep using the grown size.
    func testSnapshotListsMoreWritersThanOneBatchOnEveryCall() throws {
        let client = DDSClient()
        try client.createSession(domainId: Self.domainId, discoveryConfig: DDSBridgeDiscoveryConfig(mode: .multicast))
        defer { try? client.destroySession() }

        var writers: [any DDSWriterHandle] = []
        for index in 0..<300 {
            writers.append(
                try client.createRawWriter(
                    topicName: "rt/swift_ros2_snapshot_test/many_\(index)", typeName: Self.type,
                    qos: DDSBridgeQoSConfig(), userData: nil))
        }
        let guids = Set(writers.compactMap { client.writerGUID($0) })
        XCTAssertEqual(guids.count, 300)

        for call in 0..<3 {
            let listed = Set(try client.discoverySnapshot().publications.map(\.endpointGUID))
            XCTAssertTrue(guids.isSubset(of: listed), "call \(call)")
        }
        for writer in writers.prefix(150) { client.destroyWriter(writer) }
        let listed = Set(try client.discoverySnapshot().publications.map(\.endpointGUID))
        XCTAssertEqual(guids.intersection(listed).count, 150)
        for writer in writers.dropFirst(150) { client.destroyWriter(writer) }
    }

    /// More disposed writers than one take batch: every disposed one leaves the list and
    /// the writers that stay are listed.
    func testSnapshotTakesMoreDisposedWritersThanOneBatch() throws {
        let client = DDSClient()
        try client.createSession(domainId: Self.domainId, discoveryConfig: DDSBridgeDiscoveryConfig(mode: .multicast))
        defer { try? client.destroySession() }
        // The first call creates the builtin readers with their first batch size.
        _ = try client.discoverySnapshot()

        var writers: [any DDSWriterHandle] = []
        for index in 0..<600 {
            writers.append(
                try client.createRawWriter(
                    topicName: "rt/swift_ros2_snapshot_test/disposed_\(index)", typeName: Self.type,
                    qos: DDSBridgeQoSConfig(), userData: nil))
        }
        let guids = writers.compactMap { client.writerGUID($0) }
        XCTAssertEqual(guids.count, 600)
        // Disposed before any read sees them alive, so the take runs on the first batch size.
        for writer in writers.dropLast(10) { client.destroyWriter(writer) }

        for call in 0..<2 {
            let listed = Set(try client.discoverySnapshot().publications.map(\.endpointGUID))
            XCTAssertEqual(Set(guids).intersection(listed), Set(guids.suffix(10)), "call \(call)")
        }
        for writer in writers.suffix(10) { client.destroyWriter(writer) }
    }

    func testSnapshotListsAnotherParticipantInTheProcess() async throws {
        let observer = DDSClient()
        try observer.createSession(domainId: Self.domainId, discoveryConfig: DDSBridgeDiscoveryConfig(mode: .multicast))
        defer { try? observer.destroySession() }
        let other = DDSClient()
        try other.createSession(domainId: Self.domainId, discoveryConfig: DDSBridgeDiscoveryConfig(mode: .multicast))
        let otherParticipant = try XCTUnwrap(other.participantGUID())
        let writer = try other.createRawWriter(
            topicName: "rt/swift_ros2_snapshot_test/other", typeName: Self.type, qos: DDSBridgeQoSConfig(),
            userData: nil)
        let writerGUID = try XCTUnwrap(other.writerGUID(writer))
        let reader = try other.createRawReader(
            topicName: "rt/swift_ros2_snapshot_test/other_reader", typeName: Self.type, qos: DDSBridgeQoSConfig(),
            userData: nil, handler: { _, _ in })
        let readerGUID = try XCTUnwrap(other.readerGUID(reader))

        await waitUntil("the observer lists the other participant's endpoints", interval: .milliseconds(50)) {
            guard let snapshot = try? observer.discoverySnapshot() else { return false }
            return snapshot.publications.contains {
                $0.endpointGUID == writerGUID && $0.participantGUID == otherParticipant
            }
                && snapshot.subscriptions.contains {
                    $0.endpointGUID == readerGUID && $0.participantGUID == otherParticipant
                }
        }
        XCTAssertTrue(try observer.discoverySnapshot().participantGUIDs.contains(otherParticipant))

        // Deleting the participant disposes its endpoints and itself.
        other.destroyWriter(writer)
        other.destroyReader(reader)
        try other.destroySession()
        await waitUntil("the other participant leaves the snapshot", interval: .milliseconds(50)) {
            guard let snapshot = try? observer.discoverySnapshot() else { return false }
            return !snapshot.participantGUIDs.contains(otherParticipant)
                && !snapshot.publications.contains { $0.endpointGUID == writerGUID }
                && !snapshot.subscriptions.contains { $0.endpointGUID == readerGUID }
        }
    }
}
