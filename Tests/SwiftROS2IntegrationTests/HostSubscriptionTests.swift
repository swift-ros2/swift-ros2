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
    }

    /// The ROS 2 nodes that `Scripts/host-graph/check.sh` started.
    private struct Host {
        let environment = ProcessInfo.processInfo.environment
        let transport: TransportConfig
        let distro: ROS2Distro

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
