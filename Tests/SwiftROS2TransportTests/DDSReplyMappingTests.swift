// DDSReplyMappingTests.swift
// The two request mappings of DDS services on a server: how a request is told apart,
// what its reply carries, and what happens where the reply cannot be written.

import Foundation
import SwiftROS2TestSupport
import XCTest

@testable import SwiftROS2Transport

final class DDSReplyMappingTests: XCTestCase {
    /// The reply reader of a client on Fast DDS, as the client's request names it.
    private static let waitingReader: [UInt8] = [0x01, 0x0F] + Array(repeating: 0x33, count: 10) + [0, 0, 0x1D, 0x04]
    private static let request = Data([0x00, 0x01, 0x00, 0x00, 0xDE, 0xAD])
    private static let reply = Data([0x00, 0x01, 0x00, 0x00, 0xEE])

    /// A request as rmw_fastrtps_cpp sends it: the data alone, and the reader that waits
    /// for the reply in the related sample identity, with no sequence number.
    private static func fastDDSRequest(sequenceNumber: Int64?, reader: [UInt8] = waitingReader) -> DDSSampleInfo {
        DDSSampleInfo(
            sequenceNumber: sequenceNumber,
            related: DDSSampleIdentity(writerGUID: reader, sequenceNumber: DDSSampleIdentity.unknownSequenceNumber))
    }

    /// A server of `/echo` that answers every request with `reply` and keeps what it was
    /// asked, on a CycloneDDS that can (`relating`) or cannot send a related sample identity.
    private func makeServer(
        relating: Bool
    ) async throws -> (client: MockDDSClient, server: any TransportService, asked: Box<[Data]>) {
        let client = MockDDSClient()
        client.setWritesRelatedIdentity(relating)
        let session = DDSTransportSession(client: client)
        try await session.open(config: .ddsMulticast(domainId: 0))
        let asked = Box<[Data]>([])
        let server = try session.createServiceServer(
            name: "/echo", serviceTypeName: "std_srvs/srv/Trigger", requestTypeHash: nil, responseTypeHash: nil,
            qos: .sensorData,
            handler: { request in
                asked.mutate { $0.append(request) }
                return Self.reply
            })
        return (client, server, asked)
    }

    // MARK: - Which mapping a request is in

    func testARequestIsToldApartByItsRelatedIdentity() throws {
        // rmw_fastrtps_cpp: the data is the request, the reply names the reader and the
        // request's own sequence number.
        let fromFastDDS = try XCTUnwrap(
            DDSServedRequest(data: Self.request, info: Self.fastDDSRequest(sequenceNumber: 7)))
        XCTAssertEqual(fromFastDDS.requestCDR, Self.request)
        XCTAssertEqual(
            fromFastDDS.name, .sampleIdentity(DDSSampleIdentity(writerGUID: Self.waitingReader, sequenceNumber: 7)))

        // rmw_cyclonedds_cpp: the header in front of the request.
        let id = RMWRequestId(writerGuid: Array(repeating: 0xAB, count: 8), sequenceNumber: 9)
        let wire = SampleIdentityPrefix.encode(requestId: id, userCDR: Self.request)
        let fromCyclone = try XCTUnwrap(DDSServedRequest(data: wire, info: DDSSampleInfo()))
        XCTAssertEqual(fromCyclone.requestCDR, Self.request)
        XCTAssertEqual(fromCyclone.name, .requestHeader(id))
        // The sequence number of its sample plays no part.
        XCTAssertEqual(DDSServedRequest(data: wire, info: DDSSampleInfo(sequenceNumber: 3))?.name, .requestHeader(id))

        // No request: a related identity without the sample's sequence number (a writer
        // in this process), one that names no reader, and data too short for either.
        XCTAssertNil(DDSServedRequest(data: Self.request, info: Self.fastDDSRequest(sequenceNumber: nil)))
        XCTAssertNil(
            DDSServedRequest(
                data: Self.request,
                info: Self.fastDDSRequest(sequenceNumber: 7, reader: Array(repeating: 0, count: 16))))
        XCTAssertNil(DDSServedRequest(data: Data([0, 1]), info: Self.fastDDSRequest(sequenceNumber: 7)))
        XCTAssertNil(DDSServedRequest(data: Self.request, info: DDSSampleInfo()))
    }

    // MARK: - A client on rmw_fastrtps_cpp

    /// The handler gets the data as it came, and the reply is the handler's data alone
    /// with the related sample identity the client looks for.
    func testAFastDDSClientIsAnsweredByIdentity() async throws {
        let (client, server, asked) = try await makeServer(relating: true)
        client.setMatchedReaders(topic: "rr/echoReply", [(Self.waitingReader, "")])

        client.deliver(toTopic: "rq/echoRequest", data: Self.request, info: Self.fastDDSRequest(sequenceNumber: 7))
        let written = try await client.awaitWrite(topic: "rr/echoReply", timeout: .seconds(5))

        XCTAssertEqual(asked.value, [Self.request])
        XCTAssertEqual(written, Self.reply)
        XCTAssertEqual(
            client.relatedIdentities(topic: "rr/echoReply"),
            [DDSSampleIdentity(writerGUID: Self.waitingReader, sequenceNumber: 7)])
        try server.close()
    }

    /// The server's request reader is the one that asks a writer for what it sent before
    /// it was known; the client's reply reader is not.
    func testOnlyTheRequestReaderOfAServerTakesRequests() async throws {
        let (client, server, _) = try await makeServer(relating: true)
        let session = DDSTransportSession(client: client)
        try await session.open(config: .ddsMulticast(domainId: 0))
        let caller = try session.createServiceClient(
            name: "/other", serviceTypeName: "std_srvs/srv/Trigger", requestTypeHash: nil, responseTypeHash: nil,
            qos: .sensorData)
        XCTAssertEqual(client.topicsOfRequestReaders(), ["rq/echoRequest"])
        try caller.close()
        try server.close()
    }

    /// A client on rmw_cyclonedds_cpp is answered with its header as before, also by a
    /// server that can send a related sample identity.
    func testACycloneDDSClientIsAnsweredWithItsHeader() async throws {
        let (client, server, asked) = try await makeServer(relating: true)
        let id = RMWRequestId(writerGuid: Array(repeating: 0xAB, count: 8), sequenceNumber: 9)
        client.deliver(
            toTopic: "rq/echoRequest", data: SampleIdentityPrefix.encode(requestId: id, userCDR: Self.request),
            info: DDSSampleInfo(sequenceNumber: 4))
        let written = try await client.awaitWrite(topic: "rr/echoReply", timeout: .seconds(5))

        XCTAssertEqual(asked.value, [Self.request])
        let (replyId, body) = try SampleIdentityPrefix.decode(wirePayload: try XCTUnwrap(written))
        XCTAssertEqual(replyId, id)
        XCTAssertEqual(body, Self.reply)
        XCTAssertEqual(client.relatedIdentities(topic: "rr/echoReply"), [])
        try server.close()
    }

    /// Where the reply could not name the request, the request is not served at all: the
    /// handler does not run, and nothing is written that the client would drop.
    func testARequestOfAFastDDSClientIsDroppedWhereTheReplyCannotNameIt() async throws {
        let (client, server, asked) = try await makeServer(relating: false)
        client.setMatchedReaders(topic: "rr/echoReply", [(Self.waitingReader, "")])
        client.deliver(toTopic: "rq/echoRequest", data: Self.request, info: Self.fastDDSRequest(sequenceNumber: 7))

        // A request in the header mapping after it is served, so the first one had its turn.
        let id = RMWRequestId(writerGuid: Array(repeating: 0xAB, count: 8), sequenceNumber: 1)
        client.deliver(
            toTopic: "rq/echoRequest", data: SampleIdentityPrefix.encode(requestId: id, userCDR: Self.request),
            info: DDSSampleInfo())
        _ = try await client.awaitWrite(topic: "rr/echoReply", timeout: .seconds(5))
        XCTAssertEqual(asked.value, [Self.request])
        XCTAssertEqual(client.allWrites(topic: "rr/echoReply").count, 1)
        try server.close()
    }

    // MARK: - The reader that waits for the reply

    /// A reply is not written before the reply writer is matched with the client's
    /// reader: a request can arrive ahead of the discovery of that reader, and a reply
    /// written before the match goes nowhere.
    func testAReplyWaitsForTheClientsReader() async throws {
        let (client, server, _) = try await makeServer(relating: true)
        client.setMatchedReaders(topic: "rr/echoReply", [(Self.waitingReader, "")])
        // One query, so that the test does not rest on how many fit into the wait: a
        // 10 ms sleep took over 100 ms on a Windows runner.
        client.hideMatchedReaders(topic: "rr/echoReply", forQueries: 1)

        client.deliver(toTopic: "rq/echoRequest", data: Self.request, info: Self.fastDDSRequest(sequenceNumber: 1))
        _ = try await client.awaitWrite(topic: "rr/echoReply", timeout: .seconds(5))
        // Asked once in vain, written after the second answer.
        XCTAssertEqual(client.subscriptionQueriesBeforeRelatedWrites(topic: "rr/echoReply"), [2])

        // The next reply to the same reader does not ask again.
        client.deliver(toTopic: "rq/echoRequest", data: Self.request, info: Self.fastDDSRequest(sequenceNumber: 2))
        await waitUntil("second reply not written") { client.allWrites(topic: "rr/echoReply").count == 2 }
        XCTAssertEqual(client.subscriptionQueriesBeforeRelatedWrites(topic: "rr/echoReply"), [2, 2])
        try server.close()
    }

    /// A reader that never matches does not hold the reply for ever: it is written when
    /// the wait is over, as rmw_fastrtps_cpp's own wait ends.
    func testAReplyIsWrittenWhenTheWaitForTheReaderIsOver() async throws {
        let (client, server, _) = try await makeServer(relating: true)
        client.deliver(toTopic: "rq/echoRequest", data: Self.request, info: Self.fastDDSRequest(sequenceNumber: 1))
        let written = try await client.awaitWrite(topic: "rr/echoReply", timeout: .seconds(5))
        XCTAssertEqual(written, Self.reply)
        XCTAssertGreaterThanOrEqual(
            try XCTUnwrap(client.subscriptionQueriesBeforeRelatedWrites(topic: "rr/echoReply").first), 2)
        try server.close()
    }

    // MARK: - An action

    /// The three services of an action server answer in the mapping of each request too.
    func testAGoalOfAFastDDSActionClient() async throws {
        let client = MockDDSClient()
        client.setWritesRelatedIdentity(true)
        let session = DDSTransportSession(client: client)
        try await session.open(config: .ddsMulticast(domainId: 0))
        let goals = Box<[[UInt8]]>([])
        let server = try session.createActionServer(
            name: "/fib", actionTypeName: "example_interfaces/action/Fibonacci",
            roleTypeHashes: ActionRoleTypeHashes(
                sendGoalRequest: nil, sendGoalResponse: nil, cancelGoalRequest: nil, cancelGoalResponse: nil,
                getResultRequest: nil, getResultResponse: nil, feedbackMessage: nil, statusArray: nil),
            qos: .default,
            handlers: TransportActionServerHandlers(
                onSendGoal: { goalId, _ in
                    goals.mutate { $0.append(goalId) }
                    return (true, 3, 4)
                },
                onCancelGoal: { _ in Data() },
                onGetResult: { _ in GetResultAck(status: 4, resultCDR: Data()) }))
        let replyTopic = "rr/fib/_action/send_goalReply"
        client.setMatchedReaders(topic: replyTopic, [(Self.waitingReader, "")])

        let goalId = Array(repeating: UInt8(7), count: 16)
        let goal = Data([0x00, 0x01, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00])
        client.deliver(
            toTopic: "rq/fib/_action/send_goalRequest",
            data: ActionFrameDecoder.encodeSendGoalRequest(goalId: goalId, goalCDR: goal),
            info: Self.fastDDSRequest(sequenceNumber: 5))
        let written = try await client.awaitWrite(topic: replyTopic, timeout: .seconds(5))

        XCTAssertEqual(goals.value, [goalId])
        // accepted = true, stamp 3 s 4 ns, and no header of a request in front.
        XCTAssertEqual(
            written,
            Data([0x00, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00]))
        XCTAssertEqual(
            client.relatedIdentities(topic: replyTopic),
            [DDSSampleIdentity(writerGUID: Self.waitingReader, sequenceNumber: 5)])
        try server.close()
    }
}
