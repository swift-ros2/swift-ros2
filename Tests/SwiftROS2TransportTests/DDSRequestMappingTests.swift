// DDSRequestMappingTests.swift
// The two request mappings of DDS services on a client: which one a call takes, what
// it writes, and which reply ends it.

import Foundation
import SwiftROS2TestSupport
import XCTest

@testable import SwiftROS2Transport

final class DDSRequestMappingTests: XCTestCase {
    /// GUIDs as Fast DDS and CycloneDDS make them: the vendor's id first.
    private static let fastDDSReader: [UInt8] = [0x01, 0x0F] + Array(repeating: 0x33, count: 10) + [0, 0, 0x1A, 0x04]
    private static let cycloneReader: [UInt8] = [0x01, 0x10] + Array(repeating: 0x44, count: 10) + [0, 0, 0x0E, 0x04]
    private static let cycloneUserData = "serviceid=aa.bb.cc;typehash=RIHS01_00;"

    private static let request = Data([0x00, 0x01, 0x00, 0x00, 0xDE, 0xAD])
    private static let reply = Data([0x00, 0x01, 0x00, 0x00, 0xEE])

    private func endpoint(_ guid: [UInt8], userData: String = "") -> DDSDiscoveredEndpoint {
        DDSDiscoveredEndpoint(
            endpointGUID: guid, participantGUID: guid, topicName: "rq/echoRequest", typeName: "",
            reliability: .reliable, durability: .volatile, userData: Array(userData.utf8))
    }

    private func makeClient() async throws -> (MockDDSClient, DDSTransportSession, any TransportClient) {
        let client = MockDDSClient()
        let session = DDSTransportSession(client: client)
        try await session.open(config: .ddsMulticast(domainId: 0))
        let service = try session.createServiceClient(
            name: "/echo", serviceTypeName: "std_srvs/srv/Trigger", requestTypeHash: nil, responseTypeHash: nil,
            qos: .sensorData)
        return (client, session, service)
    }

    private func requestWriterGUID(_ client: MockDDSClient) throws -> [UInt8] {
        try XCTUnwrap(client.createdWriterHandles.first { $0.topic == "rq/echoRequest" }).guid
    }

    // MARK: - Which mapping

    func testTheMappingIsTheServersVendor() throws {
        XCTAssertEqual(try DDSRequestMapping.ofServers(requestReaders: []), .requestHeader)
        XCTAssertEqual(
            try DDSRequestMapping.ofServers(requestReaders: [endpoint(Self.fastDDSReader, userData: "typehash=x;")]),
            .sampleIdentity)
        XCTAssertEqual(
            try DDSRequestMapping.ofServers(requestReaders: [
                endpoint(Self.fastDDSReader), endpoint(Self.fastDDSReader),
            ]),
            .sampleIdentity)
        XCTAssertEqual(
            try DDSRequestMapping.ofServers(requestReaders: [
                endpoint(Self.cycloneReader, userData: Self.cycloneUserData)
            ]), .requestHeader)
        // Another vendor is called as before.
        let connext: [UInt8] = [0x01, 0x01] + Array(repeating: 0x55, count: 14)
        XCTAssertEqual(try DDSRequestMapping.ofServers(requestReaders: [endpoint(connext)]), .requestHeader)
        // rmw_cyclonedds_cpp's own mark wins over the bytes of a GUID.
        XCTAssertEqual(
            try DDSRequestMapping.ofServers(requestReaders: [
                endpoint(Self.fastDDSReader, userData: Self.cycloneUserData)
            ]), .requestHeader)
    }

    func testServersOfBothMappingsAreRefused() throws {
        XCTAssertThrowsError(
            try DDSRequestMapping.ofServers(requestReaders: [
                endpoint(Self.fastDDSReader), endpoint(Self.cycloneReader, userData: Self.cycloneUserData),
            ])
        ) { XCTAssertEqual($0 as? DDSRequestMapping.MappingError, .serversOfDifferentMappings) }
    }

    // MARK: - A server on rmw_fastrtps_cpp

    /// The request is the data alone, and the reply that names the writer and the
    /// sequence number of the request ends the call with its data as it is.
    func testAFastDDSServerGetsTheRequestAloneAndItsReplyIsFoundByIdentity() async throws {
        let (client, _, service) = try await makeClient()
        client.setMatchedReaders(topic: "rq/echoRequest", [(Self.fastDDSReader, "typehash=x;")])
        let writer = try requestWriterGUID(client)

        async let response: Data = service.call(requestCDR: Self.request, timeout: .seconds(30))
        let written = try await client.awaitWrite(topic: "rq/echoRequest", timeout: .seconds(5))
        XCTAssertEqual(written, Self.request)

        // Not this client's request, then not this request: both are left alone.
        let stranger = Self.fastDDSReader
        client.deliver(
            toTopic: "rr/echoReply", data: Data([0, 1, 0, 0, 0x01]),
            relatedIdentity: .init(writerGUID: stranger, sequenceNumber: 1))
        client.deliver(
            toTopic: "rr/echoReply", data: Data([0, 1, 0, 0, 0x02]),
            relatedIdentity: .init(writerGUID: writer, sequenceNumber: 2))
        client.deliver(
            toTopic: "rr/echoReply", data: Self.reply, relatedIdentity: .init(writerGUID: writer, sequenceNumber: 1))

        let body = try await response
        XCTAssertEqual(body, Self.reply)
        try service.close()
    }

    /// Each call is answered by the reply with its own sequence number, in any order.
    func testRepliesOutOfOrderReachTheirCalls() async throws {
        let (client, _, service) = try await makeClient()
        client.setMatchedReaders(topic: "rq/echoRequest", [(Self.fastDDSReader, "")])
        let writer = try requestWriterGUID(client)

        let count = 5
        let answers = Box<[UInt8: UInt8]>([:])
        try await withThrowingTaskGroup(of: Void.self) { group in
            for tag in UInt8(1)...UInt8(count) {
                group.addTask {
                    let reply = try await service.call(requestCDR: Data([0, 1, 0, 0, tag]), timeout: .seconds(30))
                    answers.mutate { $0[tag] = reply.last }
                }
            }
            await waitUntil("requests not written") { client.allWrites(topic: "rq/echoRequest").count == count }
            // The n-th sample of the writer has sequence number n; answer the last first,
            // each with the tag of its request plus 100.
            let requests = client.allWrites(topic: "rq/echoRequest")
            for (index, sent) in requests.enumerated().reversed() {
                client.deliver(
                    toTopic: "rr/echoReply", data: Data([0, 1, 0, 0, sent[4] + 100]),
                    relatedIdentity: .init(writerGUID: writer, sequenceNumber: Int64(index + 1)))
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(answers.value, [1: 101, 2: 102, 3: 103, 4: 104, 5: 105])
        try service.close()
    }

    /// A reply without an identity is not one of rmw_fastrtps_cpp, and its first bytes are
    /// not taken for a header that happens to fit.
    func testACallToAFastDDSServerTimesOutWithoutItsReply() async throws {
        let (client, _, service) = try await makeClient()
        client.setMatchedReaders(topic: "rq/echoRequest", [(Self.fastDDSReader, "")])
        do {
            _ = try await service.call(requestCDR: Self.request, timeout: .milliseconds(200))
            XCTFail("answered")
        } catch TransportError.requestTimeout {}
        // The sequence number of the call that gave up is not kept: its late reply ends
        // nothing, and the next call has the next number.
        let writer = try requestWriterGUID(client)
        client.deliver(
            toTopic: "rr/echoReply", data: Self.reply, relatedIdentity: .init(writerGUID: writer, sequenceNumber: 1))
        async let response: Data = service.call(requestCDR: Self.request, timeout: .seconds(30))
        await waitUntil("second request not written") { client.allWrites(topic: "rq/echoRequest").count == 2 }
        client.deliver(
            toTopic: "rr/echoReply", data: Self.reply, relatedIdentity: .init(writerGUID: writer, sequenceNumber: 2))
        let body = try await response
        XCTAssertEqual(body, Self.reply)
        try service.close()
    }

    // MARK: - The reader that waits for the reply

    /// Where CycloneDDS can send it, the request names the reader that waits for the
    /// reply, as a client of rmw_fastrtps_cpp does, and the reply may name that reader
    /// or the request's writer.
    func testARequestNamesTheReaderThatWaitsWhereItCan() async throws {
        let (client, _, service) = try await makeClient()
        client.setWritesRelatedIdentity(true)
        client.setMatchedReaders(topic: "rq/echoRequest", [(Self.fastDDSReader, "")])
        let writer = try requestWriterGUID(client)
        let reader = try XCTUnwrap(client.createdReaderHandles.first { $0.topic == "rr/echoReply" }).guid
        XCTAssertNotEqual(reader, writer)

        async let first: Data = service.call(requestCDR: Self.request, timeout: .seconds(30))
        let written = try await client.awaitWrite(topic: "rq/echoRequest", timeout: .seconds(5))
        XCTAssertEqual(written, Self.request)
        XCTAssertEqual(
            client.relatedIdentities(topic: "rq/echoRequest"),
            [DDSSampleIdentity(writerGUID: reader, sequenceNumber: DDSSampleIdentity.unknownSequenceNumber)])
        client.deliver(
            toTopic: "rr/echoReply", data: Self.reply, relatedIdentity: .init(writerGUID: reader, sequenceNumber: 1))
        let firstBody = try await first
        XCTAssertEqual(firstBody, Self.reply)

        async let second: Data = service.call(requestCDR: Self.request, timeout: .seconds(30))
        await waitUntil("second request not written") { client.allWrites(topic: "rq/echoRequest").count == 2 }
        client.deliver(
            toTopic: "rr/echoReply", data: Self.reply, relatedIdentity: .init(writerGUID: writer, sequenceNumber: 2))
        let secondBody = try await second
        XCTAssertEqual(secondBody, Self.reply)
        try service.close()
    }

    /// Where it cannot, the first request to a server that was only just seen waits for
    /// the settle time, so that the server has matched the reply reader by then.
    func testAFirstRequestThatCannotNameItsReaderWaits() async throws {
        let (client, _, service) = try await makeClient()
        client.setMatchedReaders(topic: "rq/echoRequest", [(Self.fastDDSReader, "")])
        let writer = try requestWriterGUID(client)

        let start = ContinuousClock.now
        async let response: Data = service.call(requestCDR: Self.request, timeout: .seconds(30))
        _ = try await client.awaitWrite(topic: "rq/echoRequest", timeout: .seconds(5))
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, DDSRequestExchange.settleTime)
        XCTAssertEqual(client.relatedIdentities(topic: "rq/echoRequest"), [nil])
        client.deliver(
            toTopic: "rr/echoReply", data: Self.reply, relatedIdentity: .init(writerGUID: writer, sequenceNumber: 1))
        _ = try await response
        try service.close()
    }

    // MARK: - The server changes

    /// The mapping is read at each call: the same client calls a server on
    /// rmw_cyclonedds_cpp after one on rmw_fastrtps_cpp went away.
    func testTheMappingFollowsTheServer() async throws {
        let (client, _, service) = try await makeClient()
        client.setMatchedReaders(topic: "rq/echoRequest", [(Self.fastDDSReader, "")])
        let writer = try requestWriterGUID(client)
        async let first: Data = service.call(requestCDR: Self.request, timeout: .seconds(30))
        await waitUntil("first request not written") { client.allWrites(topic: "rq/echoRequest").count == 1 }
        client.deliver(
            toTopic: "rr/echoReply", data: Self.reply, relatedIdentity: .init(writerGUID: writer, sequenceNumber: 1))
        let firstBody = try await first
        XCTAssertEqual(firstBody, Self.reply)

        client.setMatchedReaders(topic: "rq/echoRequest", [(Self.cycloneReader, Self.cycloneUserData)])
        async let second: Data = service.call(requestCDR: Self.request, timeout: .seconds(30))
        await waitUntil("second request not written") { client.allWrites(topic: "rq/echoRequest").count == 2 }
        let wire = try XCTUnwrap(client.lastWritten(topic: "rq/echoRequest"))
        let (id, body) = try SampleIdentityPrefix.decode(wirePayload: wire)
        XCTAssertEqual(body, Self.request)
        client.deliver(
            toTopic: "rr/echoReply", data: SampleIdentityPrefix.encode(requestId: id, userCDR: Self.reply), timestamp: 0
        )
        let secondBody = try await second
        XCTAssertEqual(secondBody, Self.reply)
        try service.close()
    }

    func testACallToServersOfBothMappingsWritesNothing() async throws {
        let (client, _, service) = try await makeClient()
        client.setMatchedReaders(
            topic: "rq/echoRequest", [(Self.fastDDSReader, ""), (Self.cycloneReader, Self.cycloneUserData)])
        do {
            _ = try await service.call(requestCDR: Self.request, timeout: .seconds(5))
            XCTFail("called")
        } catch let error as DDSRequestMapping.MappingError {
            XCTAssertEqual(error, .serversOfDifferentMappings)
        }
        XCTAssertTrue(client.allWrites(topic: "rq/echoRequest").isEmpty)
        try service.close()
    }

    // MARK: - An action

    /// The three services of an action take the mapping of their server too.
    func testAGoalForAFastDDSActionServer() async throws {
        let client = MockDDSClient()
        let session = DDSTransportSession(client: client)
        try await session.open(config: .ddsMulticast(domainId: 0))
        let action = try session.createActionClient(
            name: "/fib", actionTypeName: "example_interfaces/action/Fibonacci",
            roleTypeHashes: ActionRoleTypeHashes(
                sendGoalRequest: nil, sendGoalResponse: nil, cancelGoalRequest: nil, cancelGoalResponse: nil,
                getResultRequest: nil, getResultResponse: nil, feedbackMessage: nil, statusArray: nil),
            qos: .default)
        let topic = "rq/fib/_action/send_goalRequest"
        client.setMatchedReaders(topic: topic, [(Self.fastDDSReader, "")])
        let writer = try XCTUnwrap(client.createdWriterHandles.first { $0.topic == topic }).guid

        let goalId = Array(repeating: UInt8(7), count: 16)
        let goal = Data([0x00, 0x01, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00])
        async let ack = action.sendGoal(goalId: goalId, goalCDR: goal, acceptanceTimeout: .seconds(30))
        let written = try await client.awaitWrite(topic: topic, timeout: .seconds(5))
        // The frame of the request itself: encapsulation header, goal id, goal. No header of
        // a request in front.
        XCTAssertEqual(written, ActionFrameDecoder.encodeSendGoalRequest(goalId: goalId, goalCDR: goal))

        // accepted = true, stamp 3 s 4 ns.
        let accepted = Data([
            0x00, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00,
        ])
        client.deliver(
            toTopic: "rr/fib/_action/send_goalReply", data: accepted,
            relatedIdentity: .init(writerGUID: writer, sequenceNumber: 1))
        let result = try await ack
        XCTAssertTrue(result.accepted)
        XCTAssertEqual(result.stampSec, 3)
        XCTAssertEqual(result.stampNanosec, 4)
        try action.close()
    }
}
