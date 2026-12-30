import SwiftROS2TestSupport
import SwiftROS2Transport
import SwiftROS2Wire
import XCTest

final class ZenohTransportSessionTests: XCTestCase {
    // MARK: - Helpers

    private func openSession(
        wireMode: ROS2Distro? = .jazzy,
        client: MockZenohClient = MockZenohClient()
    ) async throws -> (ZenohTransportSession, MockZenohClient) {
        let session = ZenohTransportSession(client: client)
        let config = TransportConfig.zenoh(
            locator: "tcp/127.0.0.1:7447",
            wireMode: wireMode,
            connectionTimeout: 1.0
        )
        try await session.open(config: config)
        return (session, client)
    }

    // MARK: - open / close

    func testOpenWithMismatchedTransportTypeThrows() async {
        let session = ZenohTransportSession(client: MockZenohClient())
        let config = TransportConfig.ddsMulticast()
        do {
            try await session.open(config: config)
            XCTFail("Expected invalidConfiguration")
        } catch TransportError.invalidConfiguration {
            // ok
        } catch {
            XCTFail("Wrong error: \(error)")
        }
    }

    func testOpenWithoutLocatorThrows() async {
        let session = ZenohTransportSession(client: MockZenohClient())
        let config = TransportConfig(type: .zenoh, zenohLocator: nil)
        do {
            try await session.open(config: config)
            XCTFail("Expected invalidConfiguration")
        } catch TransportError.invalidConfiguration {
            // ok
        } catch {
            XCTFail("Wrong error: \(error)")
        }
    }

    func testOpenSucceedsThroughMock() async throws {
        let (session, client) = try await openSession()
        XCTAssertEqual(client.openedLocators, ["tcp/127.0.0.1:7447"])
        XCTAssertTrue(session.isConnected)
        XCTAssertEqual(session.transportType, .zenoh)
    }

    func testOpenWiresExplicitWireMode() async throws {
        let (session, _) = try await openSession(wireMode: .humble)
        XCTAssertEqual(session.resolvedWireMode, .humble)
    }

    func testOpenDefaultsToJazzyWhenNoWireModeGiven() async throws {
        let session = ZenohTransportSession(client: MockZenohClient())
        let config = TransportConfig.zenoh(
            locator: "tcp/127.0.0.1:7447",
            wireMode: nil,
            connectionTimeout: 1.0
        )
        try await session.open(config: config)
        XCTAssertEqual(session.resolvedWireMode, .jazzy)
    }

    func testOpenPropagatesConnectionFailure() async {
        let client = MockZenohClient()
        client.openShouldThrow = .sessionCreationFailed("boom")
        let session = ZenohTransportSession(client: client)
        let config = TransportConfig.zenoh(locator: "tcp/127.0.0.1:7447", connectionTimeout: 1.0)
        do {
            try await session.open(config: config)
            XCTFail("Expected connectionFailed")
        } catch TransportError.connectionFailed {
            // ok
        } catch {
            XCTFail("Wrong error: \(error)")
        }
    }

    func testCloseClearsResolvedWireMode() async throws {
        let (session, client) = try await openSession()
        try session.close()
        XCTAssertEqual(client.closedCount, 1)
        XCTAssertNil(session.resolvedWireMode)
    }

    func testCloseOfNeverOpenedSessionIsANoOp() throws {
        let client = MockZenohClient()
        client.closeShouldThrow = .sessionCloseFailed("Session not open")
        let session = ZenohTransportSession(client: client)
        XCTAssertNoThrow(try session.close())
        XCTAssertEqual(client.closedCount, 0)
    }

    func testCloseAfterFailedOpenIsANoOp() async throws {
        let client = MockZenohClient()
        client.openShouldThrow = .sessionCreationFailed("boom")
        client.closeShouldThrow = .sessionCloseFailed("Session not open")
        let session = ZenohTransportSession(client: client)
        let config = TransportConfig.zenoh(locator: "tcp/127.0.0.1:7447", connectionTimeout: 1.0)
        do {
            try await session.open(config: config)
            XCTFail("Expected connectionFailed")
        } catch TransportError.connectionFailed {
            // ok
        }
        XCTAssertNoThrow(try session.close())
        XCTAssertEqual(client.closedCount, 0)
    }

    func testCloseFailureOfAnOpenSessionIsStillReported() async throws {
        let (session, client) = try await openSession()
        client.closeShouldThrow = .sessionCloseFailed("Error code: -1")
        XCTAssertThrowsError(try session.close()) { error in
            guard case TransportError.sessionClosed = error else {
                return XCTFail("Wrong error: \(error)")
            }
        }
    }

    // MARK: - createPublisher

    func testCreatePublisherDeclaresPublisherAndLiveliness() async throws {
        let (session, client) = try await openSession(wireMode: .jazzy)
        let pub = try session.createPublisher(
            topic: "/ios/imu",
            typeName: "sensor_msgs/msg/Imu",
            typeHash: "RIHS01_abc",
            qos: .sensorData
        )
        XCTAssertTrue(pub.isActive)
        XCTAssertEqual(client.publisherDeclarations.count, 1)
        XCTAssertEqual(client.publisherDeclarations.first, "0/ios/imu/sensor_msgs::msg::dds_::Imu_/RIHS01_abc")
        XCTAssertEqual(client.livelinessDeclarations.count, 1)
        XCTAssertTrue(client.livelinessDeclarations.first?.hasPrefix("@ros2_lv/0/") == true)
    }

    func testPublishGoesThroughTheDeclaredPublisher() async throws {
        let (session, client) = try await openSession()
        let pub = try session.createPublisher(
            topic: "/conduit/imu", typeName: "sensor_msgs/msg/Imu", typeHash: "RIHS01_abc", qos: .sensorData)
        try pub.publish(data: Data([0, 1, 0, 0, 42]), timestamp: 1, sequenceNumber: 0)
        XCTAssertEqual(client.puts.count, 1)
        XCTAssertEqual(client.puts[0].key, client.publisherDeclarations[0])
    }

    func testVolatilePublisherHasNoCache() async throws {
        let (session, client) = try await openSession()
        _ = try session.createPublisher(
            topic: "/conduit/imu", typeName: "sensor_msgs/msg/Imu", typeHash: "RIHS01_abc", qos: .sensorData)
        XCTAssertEqual(
            client.publisherOptions.last,
            ZenohPublisherOptions(cacheDepth: 0, heartbeatMs: 0, blockOnCongestion: true))
    }

    /// zenoh-pico's DROP fails a put whenever another thread is sending on
    /// the session, so a reliable topic must block on congestion instead.
    func testReliablePublisherBlocksOnCongestion() async throws {
        for history: TransportQoS.History in [.keepLast(10), .keepAll] {
            let (session, client) = try await openSession()
            let qos = TransportQoS(reliability: .reliable, durability: .volatile, history: history)
            _ = try session.createPublisher(
                topic: "/joy", typeName: "sensor_msgs/msg/Joy", typeHash: "RIHS01_abc", qos: qos)
            XCTAssertEqual(client.publisherOptions.last?.blockOnCongestion, true, "\(history)")
        }
    }

    func testBestEffortPublisherDropsOnCongestion() async throws {
        let (session, client) = try await openSession()
        _ = try session.createPublisher(
            topic: "/conduit/imu", typeName: "sensor_msgs/msg/Imu", typeHash: "RIHS01_abc", qos: .bestEffort)
        XCTAssertEqual(
            client.publisherOptions.last,
            ZenohPublisherOptions(cacheDepth: 0, heartbeatMs: 0, blockOnCongestion: false))
    }

    func testReliableTransientLocalPublisherCachesDepthAndSendsHeartbeats() async throws {
        let (session, client) = try await openSession()
        let latched = TransportQoS(reliability: .reliable, durability: .transientLocal, history: .keepLast(1))
        _ = try session.createPublisher(
            topic: "/tf_static", typeName: "tf2_msgs/msg/TFMessage", typeHash: "RIHS01_abc", qos: latched)
        XCTAssertEqual(
            client.publisherOptions.last,
            ZenohPublisherOptions(cacheDepth: 1, heartbeatMs: 500, blockOnCongestion: true))
    }

    func testBestEffortTransientLocalPublisherCachesWithoutHeartbeats() async throws {
        let (session, client) = try await openSession()
        let qos = TransportQoS(reliability: .bestEffort, durability: .transientLocal, history: .keepLast(5))
        _ = try session.createPublisher(
            topic: "/camera_info", typeName: "sensor_msgs/msg/CameraInfo", typeHash: "RIHS01_abc", qos: qos)
        XCTAssertEqual(
            client.publisherOptions.last,
            ZenohPublisherOptions(cacheDepth: 5, heartbeatMs: 0, blockOnCongestion: false))
    }

    func testKeepAllTransientLocalPublisherCachesAThousandSamples() async throws {
        let (session, client) = try await openSession()
        let qos = TransportQoS(reliability: .reliable, durability: .transientLocal, history: .keepAll)
        _ = try session.createPublisher(
            topic: "/events", typeName: "std_msgs/msg/String", typeHash: "RIHS01_abc", qos: qos)
        XCTAssertEqual(
            client.publisherOptions.last,
            ZenohPublisherOptions(cacheDepth: 1000, heartbeatMs: 500, blockOnCongestion: true))
    }

    func testMatchedSubscriptionsFollowsTheZenohMatchingStatus() async throws {
        let (session, client) = try await openSession()
        let pub = try session.createPublisher(
            topic: "/conduit/imu", typeName: "sensor_msgs/msg/Imu", typeHash: "RIHS01_abc", qos: .sensorData)
        let handle = try XCTUnwrap(client.publisherHandles.first)
        handle.matching = false
        XCTAssertEqual(pub.matchedSubscriptions, false)
        handle.matching = true
        XCTAssertEqual(pub.matchedSubscriptions, true)
        handle.matching = nil
        XCTAssertNil(pub.matchedSubscriptions)
    }

    /// The client reports a session whose router is gone the way the C bridge
    /// does: unknown matching, unhealthy, and `sessionDisconnected` on put. The
    /// transport layer must surface that as unknown matching, a disconnected
    /// session, a recoverable publish error, and refuse new entities.
    func testSessionThatLostItsRouterReportsUnknownMatchingAndUnhealthy() async throws {
        let (session, client) = try await openSession()
        let pub = try session.createPublisher(
            topic: "/conduit/imu", typeName: "sensor_msgs/msg/Imu", typeHash: "RIHS01_abc", qos: .sensorData)
        let handle = try XCTUnwrap(client.publisherHandles.first)
        handle.matching = false
        XCTAssertEqual(pub.matchedSubscriptions, false)
        XCTAssertTrue(session.checkHealth())

        handle.matching = nil
        client.healthOverride = false
        client.putShouldThrow = .sessionDisconnected("Router connection lost")

        XCTAssertNil(pub.matchedSubscriptions)
        XCTAssertFalse(session.checkHealth())
        XCTAssertFalse(session.isConnected)
        XCTAssertThrowsError(try pub.publish(data: Data([1]), timestamp: 0, sequenceNumber: 0)) { error in
            guard case TransportError.sessionUnhealthy = error else {
                XCTFail("Wrong error: \(error)")
                return
            }
            XCTAssertTrue((error as? TransportError)?.isRecoverable ?? false)
        }
        XCTAssertThrowsError(
            try session.createPublisher(topic: "/x", typeName: "y", typeHash: nil, qos: .sensorData)
        ) { error in
            guard case TransportError.notConnected = error else {
                XCTFail("Wrong error: \(error)")
                return
            }
        }
    }

    func testClosedPublisherReportsUnknownAndClosesTheHandle() async throws {
        let (session, client) = try await openSession()
        let pub = try session.createPublisher(
            topic: "/conduit/imu", typeName: "sensor_msgs/msg/Imu", typeHash: "RIHS01_abc", qos: .sensorData)
        let handle = try XCTUnwrap(client.publisherHandles.first)
        try pub.close()
        XCTAssertNil(pub.matchedSubscriptions)
        XCTAssertEqual(handle.closeCount, 1)
    }

    func testCreatePublisherWithoutOpenThrowsNotConnected() {
        let session = ZenohTransportSession(client: MockZenohClient())
        XCTAssertThrowsError(
            try session.createPublisher(topic: "/x", typeName: "y", typeHash: nil, qos: .sensorData)
        ) { error in
            guard case TransportError.notConnected = error else {
                XCTFail("Wrong error: \(error)")
                return
            }
        }
    }

    func testPublishSendsAttachmentAndPayload() async throws {
        let (session, client) = try await openSession()
        let pub = try session.createPublisher(
            topic: "/ios/imu",
            typeName: "sensor_msgs/msg/Imu",
            typeHash: "RIHS01_abc",
            qos: .sensorData
        )
        let payload = Data([0x00, 0x01, 0x00, 0x00, 0xDE, 0xAD, 0xBE, 0xEF])
        try pub.publish(data: payload, timestamp: 1_000_000_000, sequenceNumber: 7)

        XCTAssertEqual(client.puts.count, 1)
        let put = client.puts[0]
        XCTAssertEqual(put.payload, payload)
        XCTAssertEqual(put.attachment?.count, 33, "Attachment must be 33 bytes")
    }

    func testPublishAfterCloseThrowsPublisherClosed() async throws {
        let (session, _) = try await openSession()
        let pub = try session.createPublisher(
            topic: "/x",
            typeName: "std_msgs/msg/String",
            typeHash: nil,
            qos: .sensorData
        )
        try pub.close()
        XCTAssertThrowsError(try pub.publish(data: Data(), timestamp: 0, sequenceNumber: 0)) { error in
            guard case TransportError.publisherClosed = error else {
                XCTFail("Wrong error: \(error)")
                return
            }
        }
    }

    func testCloseSessionAlsoClosesPublishers() async throws {
        let (session, _) = try await openSession()
        let pub = try session.createPublisher(
            topic: "/x",
            typeName: "std_msgs/msg/String",
            typeHash: nil,
            qos: .sensorData
        )
        try session.close()
        XCTAssertFalse(pub.isActive)
    }

    // MARK: - createSubscriber

    func testCreateSubscriberRegistersKeyExpr() async throws {
        let (session, client) = try await openSession(wireMode: .jazzy)
        let bytes = Box<Data?>(nil)
        let sub = try session.createSubscriber(
            topic: "/ios/imu",
            typeName: "sensor_msgs/msg/Imu",
            typeHash: "RIHS01_abc",
            qos: .sensorData
        ) { data, _ in
            bytes.value = data
        }
        XCTAssertTrue(sub.isActive)
        XCTAssertEqual(client.subscriptions.count, 1)

        let sample = ZenohSample(keyExpr: "ignored", payload: Data([0x01, 0x02]), attachment: nil)
        client.deliver(sample: sample, toKeyExpr: client.subscriptions[0].key)
        XCTAssertEqual(bytes.value, Data([0x01, 0x02]))
    }

    /// The time comes from the publisher's attachment, 0 where it has none that can be read.
    func testTheSourceTimestampIsTheOneInTheAttachment() async throws {
        let (session, client) = try await openSession(wireMode: .jazzy)
        let times = Box<[UInt64]>([])
        _ = try session.createSubscriber(
            topic: "/ios/imu", typeName: "sensor_msgs/msg/Imu", typeHash: "RIHS01_abc", qos: .sensorData
        ) { times.value.append($1) }
        let attachment = ZenohWireCodec(distro: .jazzy).buildAttachment(
            seq: 7, tsNsec: 1_767_225_600_123_456_789, gid: Array(1...16))
        for attachment in [attachment, nil, Data(), attachment.dropLast()] {
            client.deliver(
                sample: ZenohSample(keyExpr: "ignored", payload: Data([0x01]), attachment: attachment),
                toKeyExpr: client.subscriptions[0].key)
        }
        XCTAssertEqual(times.value, [1_767_225_600_123_456_789, 0, 0, 0])
    }

    // MARK: - createSubscriber: Lyrical buffer endpoints

    private let lyricalCloudKey =
        "0/e2e/points/sensor_msgs::msg::dds_::PointCloud2_/RIHS01_cloud"

    private func subscribeCloud(
        wireMode: ROS2Distro, qos: TransportQoS = .sensorData
    ) async throws -> (any TransportSubscriber, MockZenohClient, Box<[Data]>) {
        let (session, client) = try await openSession(wireMode: wireMode)
        let received = Box<[Data]>([])
        let sub = try session.createSubscriber(
            topic: "/e2e/points",
            typeName: "sensor_msgs/msg/PointCloud2",
            typeHash: "RIHS01_cloud",
            qos: qos
        ) { data, _ in
            received.value.append(data)
        }
        return (sub, client, received)
    }

    func testLyricalSubscriberAlsoListensOnTheCPUBufferGroupKey() async throws {
        let (_, client, received) = try await subscribeCloud(wireMode: .lyrical)
        XCTAssertEqual(client.subscriptions.map(\.key), [lyricalCloudKey, lyricalCloudKey + "/_buf_cpu"])

        client.deliver(
            sample: ZenohSample(keyExpr: lyricalCloudKey + "/_buf_cpu", payload: Data([0x01]), attachment: nil),
            toKeyExpr: lyricalCloudKey + "/_buf_cpu")
        client.deliver(
            sample: ZenohSample(keyExpr: lyricalCloudKey, payload: Data([0x02]), attachment: nil),
            toKeyExpr: lyricalCloudKey)
        XCTAssertEqual(received.value, [Data([0x01]), Data([0x02])])
    }

    func testLyricalSubscriberAnnouncesItselfAsACPUOnlySubscription() async throws {
        let (_, client, _) = try await subscribeCloud(wireMode: .lyrical)
        XCTAssertEqual(client.livelinessDeclarations.count, 1)
        let token = try XCTUnwrap(client.livelinessDeclarations.first)
        XCTAssertTrue(token.hasPrefix("@ros2_lv/0/mock-session-id/"), token)
        XCTAssertTrue(
            token.hasSuffix(
                "/MS/%/%/swift_ros2_node/%e2e%points/sensor_msgs::msg::dds_::PointCloud2_/RIHS01_cloud/"
                    + "::,10:,:,:,,/backends:cpu:"),
            token)
    }

    func testRollingSubscriberUsesTheCPUBufferGroupKeyToo() async throws {
        let (_, client, _) = try await subscribeCloud(wireMode: .rolling)
        XCTAssertEqual(client.subscriptions.map(\.key), [lyricalCloudKey, lyricalCloudKey + "/_buf_cpu"])
        XCTAssertEqual(client.livelinessDeclarations.count, 1)
    }

    func testLyricalTransientLocalSubscriberStaysOnTheTopicKey() async throws {
        let (_, client, _) = try await subscribeCloud(
            wireMode: .lyrical,
            qos: TransportQoS(reliability: .reliable, durability: .transientLocal, history: .keepLast(1)))
        XCTAssertEqual(client.subscriptions.map(\.key), [lyricalCloudKey])
        let token = try XCTUnwrap(client.livelinessDeclarations.first)
        XCTAssertTrue(token.contains("/MS/"), token)
        XCTAssertFalse(token.contains("backends"), token)
    }

    func testPreLyricalSubscriberUsesOnlyTheTopicKey() async throws {
        for distro: ROS2Distro in [.jazzy, .kilted] {
            let (_, client, _) = try await subscribeCloud(wireMode: distro)
            XCTAssertEqual(client.subscriptions.map(\.key), [lyricalCloudKey], "\(distro)")
            // Announced, but not as a buffer-aware subscription.
            XCTAssertEqual(client.livelinessDeclarations.count, 1, "\(distro)")
            XCTAssertFalse(client.livelinessDeclarations[0].contains("backends"), "\(distro)")
        }
    }

    func testClosingALyricalSubscriberClosesBothSubscriptionsAndItsToken() async throws {
        let client = MockZenohClient()
        let (session, _) = try await openSession(wireMode: .lyrical, client: client)
        let sub = try session.createSubscriber(
            topic: "/e2e/points", typeName: "sensor_msgs/msg/PointCloud2", typeHash: "RIHS01_cloud",
            qos: .sensorData
        ) { _, _ in }
        try sub.close()
        XCTAssertFalse(sub.isActive)
        XCTAssertEqual(client.subscriberHandles.map(\.closeCount), [1, 1])
        XCTAssertEqual(client.livelinessHandles.map(\.closeCount), [1])
    }

    func testFailedCPUBufferGroupSubscriptionClosesTheTopicSubscription() async throws {
        let client = MockZenohClient()
        client.subscribeFailsAfter = 1
        let (session, _) = try await openSession(wireMode: .lyrical, client: client)
        XCTAssertThrowsError(
            try session.createSubscriber(
                topic: "/e2e/points", typeName: "sensor_msgs/msg/PointCloud2", typeHash: "RIHS01_cloud",
                qos: .sensorData
            ) { _, _ in })
        XCTAssertEqual(client.subscriberHandles.map(\.closeCount), [1])
        XCTAssertTrue(client.livelinessDeclarations.isEmpty)
    }

    // MARK: - createSubscriber: transient-local late joiner

    private let tfStaticKey = "0/tf_static/tf2_msgs::msg::dds_::TFMessage_/RIHS01_tf"

    private func subscribeTFStatic(
        wireMode: ROS2Distro = .jazzy,
        qos: TransportQoS = TransportQoS(reliability: .reliable, durability: .transientLocal, history: .keepLast(1)),
        client: MockZenohClient = MockZenohClient()
    ) async throws -> (any TransportSubscriber, MockZenohClient, Box<[Data]>) {
        let (session, _) = try await openSession(wireMode: wireMode, client: client)
        let received = Box<[Data]>([])
        let sub = try session.createSubscriber(
            topic: "/tf_static", typeName: "tf2_msgs/msg/TFMessage", typeHash: "RIHS01_tf", qos: qos
        ) { data, _ in
            received.value.append(data)
        }
        return (sub, client, received)
    }

    private func tfSample(_ tag: UInt8, seq: Int64) -> ZenohSample {
        ZenohSample(
            keyExpr: tfStaticKey, payload: Data([tag]),
            attachment: ZenohWireCodec(distro: .jazzy).buildAttachment(
                seq: seq, tsNsec: seq * 1000, gid: [UInt8](repeating: 7, count: 16)))
    }

    func testTransientLocalSubscriberQueriesThePublisherCaches() async throws {
        for distro: ROS2Distro in [.humble, .jazzy, .kilted, .lyrical] {
            let (_, client, _) = try await subscribeTFStatic(wireMode: distro)
            let query = try XCTUnwrap(client.historyQueries.first, "\(distro)")
            let humbleKey = "0/tf_static/tf2_msgs::msg::dds_::TFMessage_/TypeHashNotSupported"
            let key = distro == .humble ? humbleKey : tfStaticKey
            XCTAssertEqual(client.subscriptions.map(\.key), [key], "\(distro)")
            XCTAssertEqual(query.keyExpr, key + "/@adv/**", "\(distro)")
            XCTAssertEqual(query.parameters, "_anyke;_max=1", "\(distro)")
            XCTAssertEqual(query.timeoutMs, 5000)
        }
    }

    func testTheHistoryQueryWaitsAsLongAsTheOptionsSay() async throws {
        let expected: [(Duration, UInt32)] = [
            (.seconds(30), 30_000), (.milliseconds(250), 250),
            // 0 would mean zenoh-pico's own 10 s.
            (.zero, 1), (.microseconds(300), 1), (.seconds(-2), 1), (.seconds(Int64.max), .max),
        ]
        let (session, client) = try await openSession(wireMode: .jazzy)
        for (timeout, _) in expected {
            _ = try session.createSubscriber(
                topic: "/map", typeName: "nav_msgs/msg/OccupancyGrid", typeHash: "RIHS01_map",
                qos: TransportQoS(reliability: .reliable, durability: .transientLocal, history: .keepLast(1)),
                nodeName: nil, nodeNamespace: nil, options: TransportSubscriberOptions(historyTimeout: timeout)
            ) { _, _ in }
        }
        XCTAssertEqual(client.historyQueries.map(\.timeoutMs), expected.map(\.1))
    }

    func testKeepAllTransientLocalSubscriberAsksForTheWholeCache() async throws {
        let (_, client, _) = try await subscribeTFStatic(
            qos: TransportQoS(reliability: .reliable, durability: .transientLocal, history: .keepAll))
        XCTAssertEqual(client.historyQueries.first?.parameters, "_anyke")
    }

    func testVolatileSubscriberDoesNotQueryHistory() async throws {
        let (_, client, _) = try await subscribeTFStatic(qos: .sensorData)
        XCTAssertTrue(client.historyQueries.isEmpty)
    }

    func testCachedSamplesArriveBeforeLiveOnesWithoutDuplicates() async throws {
        let (_, client, received) = try await subscribeTFStatic()
        let query = try XCTUnwrap(client.historyQueries.first)

        client.deliver(sample: tfSample(2, seq: 2), toKeyExpr: tfStaticKey)
        query.reply(tfSample(1, seq: 1))
        query.reply(tfSample(2, seq: 2))
        query.replyError("ignored")
        XCTAssertEqual(received.value, [])

        query.finish()
        XCTAssertEqual(received.value, [Data([1]), Data([2])])

        client.deliver(sample: tfSample(3, seq: 3), toKeyExpr: tfStaticKey)
        XCTAssertEqual(received.value, [Data([1]), Data([2]), Data([3])])
    }

    func testAFailedHistoryQueryLeavesTheLiveSubscription() async throws {
        let client = MockZenohClient()
        client.getHistoryShouldThrow = .sessionDisconnected("lost")
        let (sub, _, received) = try await subscribeTFStatic(client: client)
        XCTAssertTrue(sub.isActive)
        client.deliver(sample: tfSample(1, seq: 1), toKeyExpr: tfStaticKey)
        XCTAssertEqual(received.value, [Data([1])])
    }

    func testClosedTransientLocalSubscriberIgnoresALateHistory() async throws {
        let (sub, client, received) = try await subscribeTFStatic()
        let query = try XCTUnwrap(client.historyQueries.first)
        try sub.close()
        query.reply(tfSample(1, seq: 1))
        query.finish()
        XCTAssertEqual(received.value, [])
    }

    // MARK: - Node identity

    /// The node part of a token: `<node_id>/<entity_id>/<kind>/%/<node_ns>/<node_name>`.
    private func nodePart(_ token: String) -> (nodeId: String, entityId: String, kind: String, node: String) {
        let parts = token.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        return (parts[3], parts[4], parts[5], parts.count > 8 ? "\(parts[7])/\(parts[8])" : "")
    }

    func testTopicsAreAnnouncedUnderTheirNode() async throws {
        let (session, client) = try await openSession(wireMode: .lyrical)
        _ = try session.createPublisher(
            topic: "/e2e_s3/chatter", typeName: "std_msgs/msg/String", typeHash: "RIHS01_str",
            qos: TransportQoS(reliability: .reliable, durability: .volatile, history: .keepLast(10)),
            nodeName: "ref_node", nodeNamespace: "/e2e_s3")
        _ = try session.createSubscriber(
            topic: "/e2e_s3/imu_in", typeName: "sensor_msgs/msg/Imu", typeHash: "RIHS01_imu",
            qos: TransportQoS(reliability: .bestEffort, durability: .volatile, history: .keepLast(5)),
            nodeName: "ref_node", nodeNamespace: "/e2e_s3"
        ) { _, _ in }
        _ = try session.createServiceServer(
            name: "/e2e_s3/trigger", serviceTypeName: "std_srvs/srv/Trigger", requestTypeHash: nil,
            responseTypeHash: nil, serviceTypeHash: "RIHS01_trigger", qos: TransportQoS(),
            nodeName: "ref_node", nodeNamespace: "/e2e_s3"
        ) { $0 }

        let tokens = client.livelinessDeclarations
        XCTAssertEqual(tokens.count, 3)
        XCTAssertEqual(
            tokens[0],
            "@ros2_lv/0/mock-session-id/\(nodePart(tokens[0]).nodeId)/\(nodePart(tokens[0]).entityId)/MP/%/%e2e_s3/"
                + "ref_node/%e2e_s3%chatter/std_msgs::msg::dds_::String_/RIHS01_str/::,10:,:,:,,")
        XCTAssertTrue(
            tokens[1].hasSuffix(
                "/MS/%/%e2e_s3/ref_node/%e2e_s3%imu_in/sensor_msgs::msg::dds_::Imu_/RIHS01_imu/2::,5:,:,:,,"
                    + "/backends:cpu:"),
            tokens[1])
        XCTAssertTrue(tokens[2].contains("/SS/%/%e2e_s3/ref_node/%e2e_s3%trigger/"), tokens[2])
        // One node: one node id, a distinct entity id per entity.
        XCTAssertEqual(Set(tokens.map { nodePart($0).nodeId }).count, 1)
        XCTAssertEqual(Set(tokens.map { nodePart($0).entityId }).count, 3)
    }

    func testTopicsOfAnotherNodeGetAnotherNodeId() async throws {
        let (session, client) = try await openSession()
        for node in ["a", "b", "a"] {
            _ = try session.createPublisher(
                topic: "/chatter", typeName: "std_msgs/msg/String", typeHash: "RIHS01_str", qos: .sensorData,
                nodeName: node, nodeNamespace: "/")
        }
        let ids = client.livelinessDeclarations.map { nodePart($0).nodeId }
        XCTAssertEqual(ids[0], ids[2])
        XCTAssertNotEqual(ids[0], ids[1])
        XCTAssertEqual(client.livelinessDeclarations.map { nodePart($0).node }, ["%/a", "%/b", "%/a"])
    }

    func testTopicWithoutANodeBelongsToTheDefaultNode() async throws {
        let (session, client) = try await openSession()
        _ = try session.createPublisher(
            topic: "/e2e/imu", typeName: "sensor_msgs/msg/Imu", typeHash: "RIHS01_imu", qos: .sensorData)
        XCTAssertTrue(
            client.livelinessDeclarations[0].contains("/MP/%/%/swift_ros2_node/%e2e%imu/"),
            client.livelinessDeclarations[0])
    }

    func testRegisteredNodeDeclaresItsNodeTokenOnce() async throws {
        let (session, client) = try await openSession(wireMode: .lyrical)
        try session.registerNode(name: "ref_node", namespace: "/e2e_s3")
        try session.registerNode(name: "ref_node", namespace: "/e2e_s3/")
        _ = try session.createPublisher(
            topic: "/e2e_s3/chatter", typeName: "std_msgs/msg/String", typeHash: "RIHS01_str", qos: .sensorData,
            nodeName: "ref_node", nodeNamespace: "/e2e_s3")

        XCTAssertEqual(client.livelinessDeclarations.count, 2)
        let nodeToken = client.livelinessDeclarations[0]
        let nodeId = nodePart(nodeToken).nodeId
        XCTAssertEqual(nodeToken, "@ros2_lv/0/mock-session-id/\(nodeId)/\(nodeId)/NN/%/%e2e_s3/ref_node")
        XCTAssertEqual(nodePart(client.livelinessDeclarations[1]).nodeId, nodeId)

        // The token goes with the last registration.
        session.unregisterNode(name: "ref_node", namespace: "/e2e_s3")
        XCTAssertEqual(client.livelinessHandles[0].closeCount, 0)
        session.unregisterNode(name: "ref_node", namespace: "/e2e_s3")
        XCTAssertEqual(client.livelinessHandles[0].closeCount, 1)
        session.unregisterNode(name: "ref_node", namespace: "/e2e_s3")
        XCTAssertEqual(client.livelinessHandles[0].closeCount, 1)

        // A node registered again under the same name is a new node.
        try session.registerNode(name: "ref_node", namespace: "/e2e_s3")
        XCTAssertEqual(client.livelinessDeclarations.count, 3)
        XCTAssertNotEqual(nodePart(client.livelinessDeclarations[2]).nodeId, nodeId)
    }

    func testRootNamespaceNodeToken() async throws {
        let (session, client) = try await openSession()
        try session.registerNode(name: "talker", namespace: "/")
        let nodeId = nodePart(client.livelinessDeclarations[0]).nodeId
        XCTAssertEqual(
            client.livelinessDeclarations, ["@ros2_lv/0/mock-session-id/\(nodeId)/\(nodeId)/NN/%/%/talker"])
    }

    func testRegisterNodeOnAClosedSessionDeclaresNothing() throws {
        let client = MockZenohClient()
        let session = ZenohTransportSession(client: client)
        try session.registerNode(name: "talker", namespace: "/")
        XCTAssertTrue(client.livelinessDeclarations.isEmpty)
    }

    func testClosingTheSessionWithdrawsNodeTokens() async throws {
        let (session, client) = try await openSession()
        try session.registerNode(name: "talker", namespace: "/")
        try session.close()
        XCTAssertEqual(client.livelinessHandles.map(\.closeCount), [1])
    }

    // MARK: - Type hash in topic keys

    /// On Jazzy and later a type without a hash keys and announces a topic without the
    /// hash segment, as services and the action topics do.
    func testTopicWithoutAHashOmitsTheHashSegmentLikeAService() async throws {
        for distro: ROS2Distro in [.jazzy, .kilted, .lyrical] {
            let (session, client) = try await openSession(wireMode: distro)
            _ = try session.createPublisher(
                topic: "/e2e_s3/raw", typeName: "pkg/msg/Raw", typeHash: nil, qos: .sensorData)
            _ = try session.createSubscriber(
                topic: "/e2e_s3/raw", typeName: "pkg/msg/Raw", typeHash: nil, qos: .sensorData
            ) { _, _ in }
            _ = try session.createServiceServer(
                name: "/e2e_s3/srv", serviceTypeName: "pkg/srv/Srv", requestTypeHash: nil, responseTypeHash: nil,
                qos: TransportQoS()
            ) { $0 }

            XCTAssertEqual(client.publisherDeclarations, ["0/e2e_s3/raw/pkg::msg::dds_::Raw_"], "\(distro)")
            XCTAssertEqual(client.subscriptions.first?.key, "0/e2e_s3/raw/pkg::msg::dds_::Raw_", "\(distro)")
            XCTAssertEqual(client.queryableDeclarations.map(\.key), ["0/e2e_s3/srv/pkg::srv::dds_::Srv_"], "\(distro)")
            let tokens = client.livelinessDeclarations
            XCTAssertTrue(
                tokens[0].hasSuffix("/MP/%/%/swift_ros2_node/%e2e_s3%raw/pkg::msg::dds_::Raw_/::,10:,:,:,,"), tokens[0]
            )
            XCTAssertTrue(
                tokens[1].contains("/MS/%/%/swift_ros2_node/%e2e_s3%raw/pkg::msg::dds_::Raw_/::,10:,:,:,,"), tokens[1])
            XCTAssertTrue(
                tokens[2].hasSuffix("/SS/%/%/swift_ros2_node/%e2e_s3%srv/pkg::srv::dds_::Srv_/::,10:,:,:,,"), tokens[2])
            XCTAssertFalse(tokens.contains { $0.contains("TypeHashNotSupported") }, "\(distro)")
        }
    }

    /// Humble keys and announces every topic with `TypeHashNotSupported`, whatever
    /// hash it is given.
    func testHumbleTopicUsesThePlaceholderHash() async throws {
        for hash in ["RIHS01_abc", nil] as [String?] {
            let (session, client) = try await openSession(wireMode: .humble)
            _ = try session.createPublisher(
                topic: "/e2e_s3/imu", typeName: "sensor_msgs/msg/Imu", typeHash: hash, qos: .sensorData)
            XCTAssertEqual(
                client.publisherDeclarations, ["0/e2e_s3/imu/sensor_msgs::msg::dds_::Imu_/TypeHashNotSupported"])
            XCTAssertTrue(
                client.livelinessDeclarations[0].hasSuffix(
                    "/sensor_msgs::msg::dds_::Imu_/TypeHashNotSupported/::,10:,:,:,,"),
                client.livelinessDeclarations[0])
        }
    }

    /// A subscription that takes every version of its type has a wildcard where its key has the
    /// hash, and a token with all 13 components, because rmw_zenoh_cpp rejects a shorter one.
    func testSubscriberOfAnyTypeHash() async throws {
        let options = TransportSubscriberOptions(matchesAnyTypeHash: true)
        let latched = TransportQoS(reliability: .reliable, durability: .transientLocal, history: .keepLast(1))
        let type = "sensor_msgs::msg::dds_::PointCloud2_"
        let zeros = "RIHS01_0000000000000000000000000000000000000000000000000000000000000000"
        let subscribe = {
            (distro: ROS2Distro, typeHash: String?, qos: TransportQoS) async throws -> MockZenohClient in
            let (session, client) = try await self.openSession(wireMode: distro)
            _ = try session.createSubscriber(
                topic: "/e2e/points", typeName: "sensor_msgs/msg/PointCloud2", typeHash: typeHash, qos: qos,
                nodeName: "tool", nodeNamespace: "/", options: options
            ) { _, _ in }
            return client
        }
        let token = { (client: MockZenohClient) in
            client.livelinessDeclarations[0].components(separatedBy: "/tool/%e2e%points/").last
        }

        for distro: ROS2Distro in [.jazzy, .kilted] {
            let client = try await subscribe(distro, nil, .sensorData)
            XCTAssertEqual(client.subscriptions.map(\.key), ["0/e2e/points/\(type)/*"], "\(distro)")
            XCTAssertEqual(token(client), "\(type)/\(zeros)/::,10:,:,:,,", "\(distro)")
            XCTAssertEqual(client.livelinessDeclarations[0].components(separatedBy: "/").count, 13)
        }
        for distro: ROS2Distro in [.lyrical, .rolling] {
            let client = try await subscribe(distro, nil, .sensorData)
            XCTAssertEqual(
                client.subscriptions.map(\.key), ["0/e2e/points/\(type)/*", "0/e2e/points/\(type)/*/_buf_cpu"],
                "\(distro)")
            XCTAssertEqual(token(client), "\(type)/\(zeros)/::,10:,:,:,,/backends:cpu:", "\(distro)")
        }

        // What the caches hold is asked for with the same wildcard.
        let cached = try await subscribe(.jazzy, nil, latched)
        XCTAssertEqual(cached.historyQueries.map(\.keyExpr), ["0/e2e/points/\(type)/*/@adv/**"])

        // Humble has one placeholder for every type, and a hash that is given is used.
        let humble = try await subscribe(.humble, nil, .sensorData)
        XCTAssertEqual(humble.subscriptions.map(\.key), ["0/e2e/points/\(type)/TypeHashNotSupported"])
        XCTAssertEqual(token(humble), "\(type)/TypeHashNotSupported/::,10:,:,:,,")
        let exact = try await subscribe(.jazzy, "RIHS01_cloud", .sensorData)
        XCTAssertEqual(exact.subscriptions.map(\.key), ["0/e2e/points/\(type)/RIHS01_cloud"])
        XCTAssertEqual(token(exact), "\(type)/RIHS01_cloud/::,10:,:,:,,")
    }

    // MARK: - Publisher GID

    private func publishedGid(_ client: MockZenohClient, key: String) throws -> [UInt8] {
        let attachment = try XCTUnwrap(client.putsByKey[key]?.last?.attachment)
        return Array(attachment[17..<33])
    }

    /// Every publisher sends the GID rmw_zenoh_cpp derives from its MP token, which
    /// `ros2 topic info -v` shows, even two publishers of one topic.
    func testEveryPublisherSendsTheGidOfItsToken() async throws {
        let (session, client) = try await openSession(wireMode: .lyrical)
        var publishers: [any TransportPublisher] = []
        for (topic, node) in [("/e2e_s3/dup", "a"), ("/e2e_s3/dup", "b"), ("/e2e_s3/imu", "a")] {
            let pub = try session.createPublisher(
                topic: topic, typeName: "std_msgs/msg/String", typeHash: "RIHS01_str", qos: .sensorData,
                nodeName: node, nodeNamespace: "/e2e_s3")
            try pub.publish(data: Data([0, 1, 0, 0]), timestamp: 1, sequenceNumber: 0)
            publishers.append(pub)
        }
        let gids = client.puts.map { Array($0.attachment![17..<33]) }
        XCTAssertEqual(gids.count, 3)
        XCTAssertEqual(Set(gids).count, 3)
        XCTAssertEqual(gids, client.livelinessDeclarations.map { ZenohWireCodec.entityGid(livelinessToken: $0) })
    }

    /// A GID manager given to the session gives every publisher its GID.
    func testGidManagerGivesEveryPublisherItsGid() async throws {
        let client = MockZenohClient()
        let gidManager = GIDManager()
        let session = ZenohTransportSession(client: client, gidManager: gidManager)
        try await session.open(config: .zenoh(locator: "tcp/127.0.0.1:7447", wireMode: .jazzy))
        for topic in ["/a", "/b"] {
            let pub = try session.createPublisher(
                topic: topic, typeName: "std_msgs/msg/String", typeHash: "RIHS01_str", qos: .sensorData)
            try pub.publish(data: Data([0, 1, 0, 0]), timestamp: 1, sequenceNumber: 0)
        }
        XCTAssertEqual(
            client.puts.map { Array($0.attachment![17..<33]) },
            [gidManager.getOrCreateGid(), gidManager.getOrCreateGid()])
    }
}
