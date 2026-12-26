import Foundation
import SwiftROS2CDR
import SwiftROS2ExampleInterfaces
import SwiftROS2TestSupport
import SwiftROS2Transport
import TypeDescriptionInterfaces
import XCTest

@testable import SwiftROS2

/// `createRawClient`: requests and responses as bytes, for services known by name only.
final class RawClientTests: XCTestCase {
    private static let hash = "RIHS01_" + String(repeating: "ab", count: 32)

    private func makeNode(
        _ session: any TransportSession, distro: ROS2Distro = .jazzy
    ) async throws -> ROS2Node {
        let context = try await ROS2Context(
            transport: .zenoh(locator: "tcp/mock:7447"), distro: distro, session: session)
        return try await context.createNode(
            name: "tool", namespace: "/ns", options: ROS2NodeOptions(startParameterServices: false))
    }

    func testTheServerGetsTheBytesOfTheRequestAndTheClientThoseOfTheResponse() async throws {
        let session = MockTransportSession()
        session.installEchoServiceTransport()
        let node = try await makeNode(session)
        _ = try await node.createService(TriggerSrv.self, name: "arm") { _ in
            TriggerSrv.Response(success: true, message: "armed")
        }
        let client = try await node.createRawClient(name: "arm", typeName: "std_srvs/srv/Trigger", typeHash: nil)
        XCTAssertEqual(client.name, "/ns/arm")
        XCTAssertEqual(client.typeName, "std_srvs/srv/Trigger")
        try await client.waitForService(timeout: .seconds(1))
        let response = try await client.call(Data([0, 1, 0, 0, 0]), timeout: .seconds(1))
        XCTAssertEqual(response, Data([0, 1, 0, 0, 1, 0, 0, 0, 6, 0, 0, 0]) + Data("armed".utf8) + [0])
    }

    /// rmw_zenoh_cpp answers only on the key with the hash of its service type. Humble has no
    /// hashes, whatever the caller passes.
    func testTheZenohKeyHasTheServiceTypesNameAndHash() async throws {
        for (distro, last) in [(ROS2Distro.jazzy, Self.hash), (.humble, "TypeHashNotSupported")] {
            let zenoh = RecordingZenohClient()
            zenoh.getReply = { _, payload in payload }
            let node = try await makeNode(ZenohTransportSession(client: zenoh), distro: distro)
            let client = try await node.createRawClient(
                name: "/api/start", typeName: "a_msgs/srv/ChangeMode", typeHash: Self.hash)
            let request = Data([0, 1, 0, 0, 7, 8, 9])
            let response = try await client.call(request, timeout: .seconds(1))
            XCTAssertEqual(response, request)
            XCTAssertEqual(zenoh.gets.map(\.keyExpr), ["0/api/start/a_msgs::srv::dds_::ChangeMode_/\(last)"])
            XCTAssertEqual(zenoh.gets.map(\.payload), [request])
            let tokens = zenoh.livelinessTokens.filter { $0.contains("/SC/") }
            XCTAssertEqual(tokens.count, 1)
            XCTAssertTrue(
                tokens[0].contains("/%ns/tool/%api%start/a_msgs::srv::dds_::ChangeMode_/\(last)/"), tokens[0])
        }
    }

    func testAClientThatCannotCallSaysWhy() async throws {
        let session = MockTransportSession()
        session.installNeverRespondingServiceTransport()
        let node = try await makeNode(session)
        let client = try await node.createRawClient(name: "/slow", typeName: "a_msgs/srv/Slow", typeHash: nil)
        func failure(_ request: Data) async -> ServiceError? {
            do {
                _ = try await client.call(request, timeout: .milliseconds(20))
                return nil
            } catch { return error as? ServiceError }
        }
        guard case .timeout = await failure(Data([0, 1, 0, 0])) else { return XCTFail("no timeout") }
        guard case .requestEncodingFailed = await failure(Data([0, 1, 0])) else { return XCTFail("sent 3 bytes") }
        XCTAssertTrue(client.isActive)
        await node.destroy()
        XCTAssertFalse(client.isActive, "the node closes its clients")
        guard case .clientClosed = await failure(Data([0, 1, 0, 0])) else { return XCTFail("called when closed") }
    }

    // MARK: - typeDescription(of:typeHash:fromNode:namespace:timeout:)

    func testANodeIsAskedForATypeThroughItsOwnService() async throws {
        let session = MockTransportSession()
        session.installEchoServiceTransport()
        let node = try await makeNode(session)
        let requests = Box<[GetTypeDescriptionSrv.Request]>([])
        let answer = GetTypeDescriptionSrv.Response(
            successful: true,
            typeSources: [TypeSource(typeName: "a_msgs/msg/Mode", encoding: "msg", rawFileContents: "uint8 mode")])
        for name in ["/car/planner/get_type_description", "/base/get_type_description"] {
            _ = try await node.createService(GetTypeDescriptionSrv.self, name: name) { request in
                requests.append(request)
                return answer
            }
        }
        for (name, namespace) in [("planner", "/car"), ("base", "/")] {
            let response = try await node.typeDescription(
                of: "a_msgs/msg/Mode", typeHash: Self.hash, fromNode: name, namespace: namespace)
            XCTAssertEqual(response, answer)
        }
        let request = GetTypeDescriptionSrv.Request(
            typeName: "a_msgs/msg/Mode", typeHash: Self.hash, includeTypeSources: true)
        XCTAssertEqual(requests.value, [request, request])
        XCTAssertEqual(session.clients.map(\.isActive), [false, false], "a client outlives its question")
    }

    func testANodeThatDoesNotKnowTheTypeOrDoesNotAnswer() async throws {
        let session = MockTransportSession()
        session.installEchoServiceTransport()
        let node = try await makeNode(session)
        _ = try await node.createService(GetTypeDescriptionSrv.self, name: "/base/get_type_description") { _ in
            GetTypeDescriptionSrv.Response(successful: false, failureReason: "not in use")
        }
        do {
            _ = try await node.typeDescription(of: "a_msgs/msg/Mode", typeHash: Self.hash, fromNode: "base")
            XCTFail("a refusal is an answer")
        } catch ServiceError.handlerFailed(let reason) { XCTAssertEqual(reason, "not in use") }

        session.installNeverRespondingServiceTransport()
        do {
            _ = try await node.typeDescription(
                of: "a_msgs/msg/Mode", typeHash: Self.hash, fromNode: "base", timeout: .milliseconds(20))
            XCTFail("nobody answered")
        } catch ServiceError.timeout {}
        XCTAssertEqual(session.clients.map(\.isActive), [false, false])
    }
}
