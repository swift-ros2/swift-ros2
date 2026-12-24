import Foundation
import SwiftROS2
import SwiftROS2TestFixtures
import SwiftROS2TestSupport
import XCTest

#if !os(Windows)  // the script needs bash
    /// Subscriptions to real ROS 2 nodes, the ones `Scripts/host-graph/check.sh` starts. Skips
    /// without its environment:
    ///
    ///     Scripts/host-graph/check.sh rmw_zenoh_cpp swift test --filter HostSubscriptionTests
    ///
    /// With a DDS RMW, `.dds` resolves to rcl on Linux RCL builds, so that backend is tested there.
    final class HostSubscriptionTests: XCTestCase {
        /// What a real publisher cached before the subscription existed arrives whole.
        func testALargeLatchedMessageArrives() async throws {
            let host = try Host()
            let size = try XCTUnwrap(Int(host.environment["ROS2_HOST_LATCHED_BYTES"] ?? ""))
            let context = try await host.makeContext()
            let node = try await context.createNode(name: "late_joiner")

            let received = Box<[PointCloud2]>([])
            let subscription = try await node.createSubscription(
                PointCloud2.self, topic: "/gt34/cloud_map", qos: .latched, delivery: .latestOnly,
                options: SubscriptionOptions(historyTimeout: .seconds(30))
            ) { received.append($0) }
            await waitUntil("the latched message never arrived", timeout: 30) { !received.value.isEmpty }

            let cloud = try XCTUnwrap(received.value.first)
            XCTAssertEqual(cloud.width, UInt32(size))
            XCTAssertEqual(cloud.data.count, size)
            // graph_node.py counts from 0 to 250 over and over.
            var expected = Data(capacity: size + 251)
            while expected.count < size { expected.append(contentsOf: 0..<251) }
            XCTAssertTrue(Data(cloud.data) == expected.prefix(size), "the message arrived corrupted")
            subscription.cancel()
            await context.shutdown()
        }

        /// Raw subscriptions to types known by name only, without their hashes: what is published
        /// live arrives, what was cached before arrives, and the host lists the subscriptions.
        ///
        /// The image matters from Lyrical on: a publisher of a type with a `uint8[]` sends nothing
        /// to a subscription whose liveliness token it has not accepted.
        func testMessagesOfTypesKnownByNameArrive() async throws {
            let host = try Host()
            let size = try XCTUnwrap(Int(host.environment["ROS2_HOST_LATCHED_BYTES"] ?? ""))
            let context = try await host.makeContext()
            let node = try await context.createNode(name: "raw_reader", namespace: "/tools")

            let images = Box<[ROS2RawMessage]>([])
            let footprints = Box<[ROS2RawMessage]>([])
            let clouds = Box<[ROS2RawMessage]>([])
            let start = ContinuousClock.now
            let subscriptions = [
                try await node.createRawSubscription(topic: "/gt34/image", typeName: "sensor_msgs/msg/Image") {
                    images.append($0)
                },
                try await node.createRawSubscription(
                    topic: "/gt34/footprint", typeName: "geometry_msgs/msg/PolygonStamped", qos: .reliableSensor
                ) { footprints.append($0) },
                try await node.createRawSubscription(
                    topic: "/gt34/cloud_map", typeName: "sensor_msgs/msg/PointCloud2", qos: .latched,
                    options: SubscriptionOptions(historyTimeout: .seconds(30))
                ) { clouds.append($0) },
            ]
            guard await eventually({ images.value.count >= 3 }) else { return XCTFail("no image arrived") }
            await waitUntil("no footprint arrived") { !footprints.value.isEmpty }
            await waitUntil("the latched cloud never arrived", timeout: 30) { !clouds.value.isEmpty }

            // Two messages of a 5 Hz topic are 200 ms apart, give or take the host's timer.
            let times = images.value.map(\.receivedAt)
            XCTAssertGreaterThan(try XCTUnwrap(times.first), start)
            XCTAssertGreaterThan(times[2] - times[0], .milliseconds(200))
            let image = try XCTUnwrap(images.value.first).decode(as: Image.self)
            XCTAssertEqual(image.header.frameId, "camera")
            XCTAssertEqual(image.data.count, 30_000)
            // Header (stamp, "base_link"), then one Point32: 4 + 8 + 4 + 10 + 2 (padding) + 4 + 12.
            XCTAssertEqual(footprints.value.first?.size, 44)
            let cloud = try XCTUnwrap(clouds.value.first)
            XCTAssertEqual(cloud.distro, host.distro)
            XCTAssertGreaterThan(cloud.size, size)
            XCTAssertEqual(try cloud.decode(as: PointCloud2.self).data.count, size)

            // `ros2 topic info -v` on the host names the subscriptions.
            let listed = Box<Set<String>>([])
            let nodeName = host.namesCycloneDDSNodes ? "/tools/raw_reader" : Host.unnamedNode
            _ = try await node.createSubscription(
                StringMsg.self, topic: "/gt34/subscribers", qos: .default, delivery: .latestOnly
            ) { listed.value = Self.subscribers(of: nodeName, in: $0.data) }
            var expected: Set = [
                "/gt34/image sensor_msgs/msg/Image reliable:false transientLocal:false",
                "/gt34/cloud_map sensor_msgs/msg/PointCloud2 reliable:true transientLocal:true",
            ]
            #if !SWIFT_ROS2_RCL
                // rcl reads a type whose support is not bundled through a DDS reader of its own,
                // which belongs to no ROS node.
                expected.insert("/gt34/footprint geometry_msgs/msg/PolygonStamped reliable:true transientLocal:false")
            #endif
            await eventually { listed.value == expected }
            XCTAssertEqual(listed.value, expected)

            for subscription in subscriptions { subscription.cancel() }
            let count = images.value.count
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertLessThanOrEqual(images.value.count, count + 1, "a cancelled subscription still delivers")
            await waitUntil("the host still lists cancelled subscriptions") { listed.value.isEmpty }
            await context.shutdown()

            // rmw_zenoh_cpp warns of every liveliness token it cannot read.
            let log = try String(contentsOfFile: XCTUnwrap(host.environment["ROS2_HOST_NODE_LOG"]), encoding: .utf8)
            XCTAssertFalse(log.contains("liveliness"), log)
        }

        /// What `/gt34/subscribers` says of the subscriptions of `node`.
        private static func subscribers(of node: String, in report: String) -> Set<String> {
            struct Subscriber: Decodable {
                let topic, type, node: String
                let reliable, transientLocal: Bool
            }
            let subscribers = (try? JSONDecoder().decode([Subscriber].self, from: Data(report.utf8))) ?? []
            return Set(
                subscribers.filter { $0.node == node }.map {
                    "\($0.topic) \($0.type) reliable:\($0.reliable) transientLocal:\($0.transientLocal)"
                })
        }
    }

    /// The ROS 2 nodes that `Scripts/host-graph/check.sh` started.
    private struct Host {
        let environment = ProcessInfo.processInfo.environment
        let transport: TransportConfig
        let distro: ROS2Distro

        /// What a host calls the node of a DDS endpoint that it knows no node of.
        static let unnamedNode = "_CREATED_BY_BARE_DDS_APP_/_CREATED_BY_BARE_DDS_APP_"

        /// Whether the host knows the nodes of CycloneDDS participants. From Kilted on,
        /// rmw_fastrtps_cpp does not, those of rmw_cyclonedds_cpp among them.
        var namesCycloneDDSNodes: Bool {
            guard environment["ROS2_HOST_RMW"] == "rmw_fastrtps_cpp" else { return true }
            return distro == .humble || distro == .jazzy
        }

        init() throws {
            guard let domainId = environment["ROS2_HOST_DOMAIN_ID"].flatMap(Int.init) else {
                throw XCTSkip("Run through Scripts/host-graph/check.sh, which starts ROS 2 nodes")
            }
            let locator = environment["ROS2_HOST_LOCATOR"] ?? ""
            transport =
                locator.isEmpty ? .ddsMulticast(domainId: domainId) : .zenoh(locator: locator, domainId: domainId)
            distro = try XCTUnwrap(environment["ROS2_HOST_DISTRO"].flatMap(ROS2Distro.init))
        }

        func makeContext() async throws -> ROS2Context {
            try await ROS2Context(transport: transport, distro: distro)
        }
    }
#endif
