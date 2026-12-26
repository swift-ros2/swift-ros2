import Foundation
import SwiftROS2
import SwiftROS2Dynamic
import SwiftROS2ExampleInterfaces
import SwiftROS2TestSupport
import TypeDescriptionInterfaces
import XCTest

#if !os(Windows)  // the script needs bash
    /// Types and services known by name only, beside the real ROS 2 nodes that
    /// `Scripts/host-graph/check.sh` starts: the nodes say what the types are, and their
    /// services are called with bytes. Skips without its environment:
    ///
    ///     Scripts/host-graph/check.sh rmw_zenoh_cpp swift test --filter HostTypeTests
    ///
    /// Not over rmw_fastrtps_cpp: the services of CycloneDDS and Fast DDS do not reach each
    /// other, because the two carry the identity of a request in different places.
    final class HostTypeTests: XCTestCase {
        /// The part of the JSON of `Scripts/host-graph/report.py` that has hashes.
        private struct Report: Decodable {
            struct Endpoint: Decodable, Hashable { let type, hash, node: String }
            let topics, subscribedTopics, services: [Endpoint]

            init(_ host: Host) throws {
                let path = try XCTUnwrap(host.environment["ROS2_HOST_REPORT"])
                self = try JSONDecoder().decode(Self.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
            }
        }

        /// The host, or a skip where its services cannot be called or, with `asking`, where the
        /// backend cannot ask for a type.
        private static func host(asking: Bool) throws -> Host {
            let host = try Host()
            try XCTSkipIf(host.environment["ROS2_HOST_RMW"] == "rmw_fastrtps_cpp", "Fast DDS answers no CycloneDDS")
            #if SWIFT_ROS2_RCL
                let isRcl = (host.environment["ROS2_HOST_LOCATOR"] ?? "").isEmpty
                try XCTSkipIf(asking && isRcl, "RCL has no support for the type of the question")
            #endif
            return host
        }

        private func describe(
            _ type: String, _ hash: String, by nodeName: String, _ node: ROS2Node, timeout: Duration = .seconds(10)
        ) async throws -> GetTypeDescriptionSrv.Response {
            let slash = try XCTUnwrap(nodeName.lastIndex(of: "/"))
            return try await node.typeDescription(
                of: type, typeHash: hash, fromNode: String(nodeName[nodeName.index(after: slash)...]),
                namespace: slash == nodeName.startIndex ? "/" : String(nodeName[..<slash]), timeout: timeout)
        }

        /// Every type of the nodes' topics, services and actions, by the hash the graph has.
        func testNodesDescribeTheirTypes() async throws {
            let host = try Self.host(asking: true)
            let report = try Report(host)
            let context = try await host.makeContext()
            let node = try await context.createNode(name: "asker", namespace: "/tools")

            let messages = Set(report.topics + report.subscribedTopics)
            XCTAssertGreaterThan(messages.count, 8)
            for endpoint in messages {
                let answer = try await describe(endpoint.type, endpoint.hash, by: endpoint.node, node)
                let type = try DynamicMessageType(answer.typeDescription, sources: answer.typeSources)
                XCTAssertEqual(type.name, endpoint.type)
                XCTAssertFalse(type.fields.isEmpty, endpoint.type)
            }
            let services = Set(report.services)
            XCTAssertGreaterThan(services.count, 8)
            for endpoint in services {
                let answer = try await describe(endpoint.type, endpoint.hash, by: endpoint.node, node)
                let type = try DynamicServiceType(answer.typeDescription, sources: answer.typeSources)
                XCTAssertEqual(type.name, endpoint.type)
            }

            // The node looks types up by their hash, and a hash it does not have it refuses.
            let unknown = "RIHS01_" + String(repeating: "5", count: 64)
            do {
                _ = try await describe("std_msgs/msg/String", unknown, by: "/helper", node)
                XCTFail("described a type nobody has")
            } catch ServiceError.handlerFailed(let reason) { XCTAssertFalse(reason.isEmpty) }
            do {
                _ = try await describe("std_msgs/msg/String", unknown, by: "/nobody", node, timeout: .seconds(1))
                XCTFail("a node that is not there answered")
            } catch ServiceError.serviceUnavailable {}
            await context.shutdown()
        }

        /// A message is read, and a service called, with nothing but what the node said of them.
        func testAMessageAndACallOfDescribedTypes() async throws {
            let host = try Self.host(asking: true)
            let report = try Report(host)
            let context = try await host.makeContext()
            let node = try await context.createNode(name: "asker", namespace: "/tools")

            let image = try XCTUnwrap(report.topics.first { $0.type == "sensor_msgs/msg/Image" })
            let imageAnswer = try await describe(image.type, image.hash, by: image.node, node)
            let imageType = try DynamicMessageType(imageAnswer.typeDescription, sources: imageAnswer.typeSources)
            let images = Box<[ROS2RawMessage]>([])
            let subscription = try await node.createRawSubscription(
                topic: "/gt34/image", typeName: image.type, typeHash: image.hash
            ) { images.append($0) }
            await waitUntil("no image arrived") { !images.value.isEmpty }
            let message = try DynamicMessage(type: imageType, data: XCTUnwrap(images.value.first).data)
            XCTAssertEqual(message.trailingByteCount, 0)
            guard case .message(let header) = message.value(ofField: "header"),
                case .string("camera") = header.value(ofField: "frame_id")
            else { return XCTFail("\(message)") }
            subscription.cancel()

            let name = "/gt34/graph_node/get_parameters"
            let service = try XCTUnwrap(
                report.services.first { $0.type == "rcl_interfaces/srv/GetParameters" && $0.node == "/gt34/graph_node" }
            )
            let answer = try await describe(service.type, service.hash, by: service.node, node)
            let type = try DynamicServiceType(answer.typeDescription, sources: answer.typeSources)
            let client = try await node.createRawClient(name: name, typeName: service.type, typeHash: service.hash)
            try await client.waitForService(timeout: .seconds(10))
            let bytes = try await client.call(
                type.request.encode(["names": ["use_sim_time", "use_sim_time"]]), timeout: .seconds(10))
            let response = try DynamicMessage(type: type.response, data: bytes)
            XCTAssertEqual(response.trailingByteCount, 0)
            // PARAMETER_BOOL, once for each name.
            guard case .array(let values) = response.value(ofField: "values") else { return XCTFail("\(response)") }
            let types = values.map { value -> Double? in
                guard case .message(let value) = value else { return nil }
                return value.value(ofField: "type")?.number
            }
            XCTAssertEqual(types, [1, 1])
            await context.shutdown()
        }

        /// The response of `std_srvs/srv/Trigger` as the node wrote it, on every backend.
        func testACallWithBytes() async throws {
            let host = try Self.host(asking: false)
            let service = try XCTUnwrap(Report(host).services.first { $0.type == "std_srvs/srv/Trigger" })
            let context = try await host.makeContext()
            let node = try await context.createNode(name: "caller", namespace: "/tools")
            let client = try await node.createRawClient(
                name: "/gt34/reset", typeName: service.type, typeHash: service.hash)
            try await client.waitForService(timeout: .seconds(10))
            // An empty message has one byte.
            let response = try await client.call(Data([0, 1, 0, 0, 0]), timeout: .seconds(10))
            let trigger = ROS2RawMessage(data: response, receivedAt: .now, distro: host.distro)
            XCTAssertEqual(try trigger.decode(as: TriggerSrv.Response.self), TriggerSrv.Response())
            await context.shutdown()
        }
    }
#endif
