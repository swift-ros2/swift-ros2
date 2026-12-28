// DDSRequestExchange.swift
// The two sides of one DDS service. The client side (DDSRequestExchange) writes a
// request in the mapping the server's RMW reads and pairs each reply with its request;
// the server side (DDSReplyExchange) answers a request in the mapping it came in.

import Foundation

/// How a DDS service request says which request it is, so that its reply can name it.
/// The RMWs of ROS 2 do not agree on it, and a request in the mapping a server does not
/// read is refused, dropped, or read with every field 16 bytes off.
enum DDSRequestMapping: Equatable {
    /// `rmw_cyclonedds_cpp`: a 16-byte header (`RMWRequestId`) in front of the data of
    /// the request, which the server copies in front of the data of the reply.
    case requestHeader
    /// `rmw_fastrtps_cpp`: nothing in the data. A request is known by its writer's GUID
    /// and the RTPS sequence number of its sample, and the reply carries the two beside
    /// its data, as its related sample identity (DDS-RPC, in the sample's inline QoS).
    case sampleIdentity

    /// The vendor id of eProsima, which Fast DDS puts in the first two bytes of the
    /// GUID of every participant it creates (RTPS 2.5, 9.3.1.5).
    static let eProsimaVendorId: [UInt8] = [0x01, 0x0F]
    /// The USER_DATA entry of a service endpoint of `rmw_cyclonedds_cpp`.
    static let cycloneServiceIdKey = Array("serviceid=".utf8)

    enum MappingError: Error, Equatable, LocalizedError {
        /// The service has servers of both mappings, and one request cannot be written
        /// for both.
        case serversOfDifferentMappings

        var errorDescription: String? {
            "The service has servers on rmw_fastrtps_cpp and on another RMW; a request can be written for one only"
        }
    }

    /// Whether the server that owns `requestReader` reads requests in the
    /// sample-identity mapping: a Fast DDS endpoint.
    static func readsSampleIdentity(_ requestReader: DDSDiscoveredEndpoint) -> Bool {
        requestReader.endpointGUID.starts(with: eProsimaVendorId)
            && !requestReader.userData.contains(subsequence: cycloneServiceIdKey)
    }

    /// The mapping of the servers whose request readers a request writer is matched
    /// with. Without a matched reader it is the header mapping, in which a request then
    /// reaches no one.
    static func ofServers(requestReaders: [DDSDiscoveredEndpoint]) throws -> DDSRequestMapping {
        let sampleIdentityCount = requestReaders.filter(readsSampleIdentity).count
        if sampleIdentityCount == 0 { return .requestHeader }
        guard sampleIdentityCount == requestReaders.count else { throw MappingError.serversOfDifferentMappings }
        return .sampleIdentity
    }
}

extension Array where Element: Equatable {
    fileprivate func contains(subsequence needle: [Element]) -> Bool {
        guard !needle.isEmpty, count >= needle.count else { return false }
        return (0...(count - needle.count)).contains { self[$0..<($0 + needle.count)].elementsEqual(needle) }
    }
}

/// The requests of one service client that wait for a reply.
///
/// `call` writes a request in the mapping of the servers its writer is matched with at
/// that moment, and `handleReply`, which the reply reader calls, pairs a reply of
/// either mapping with its request.
final class DDSRequestExchange: @unchecked Sendable {
    private let client: any DDSClientProtocol
    /// `guid` of the request header: 8 random bytes, which a server of the header
    /// mapping echoes.
    private let headerGuid: [UInt8]
    private let pending = ClientPendingTable()

    private let lock = NSLock()
    /// The key of the last call in `pending`, and its `seq` in the request header.
    private var lastKey: Int64 = 0
    /// The request writer's GUID, which a reply in the sample-identity mapping names.
    private var requestWriterGUID: [UInt8]?
    /// The reply reader's GUID, which such a reply names instead when the request named
    /// the reader.
    private var replyReaderGUID: [UInt8]?
    /// The requests written in the sample-identity mapping that wait for a reply: the
    /// RTPS sequence number of each, and its key in `pending`.
    private var keyBySequenceNumber: [Int64: Int64] = [:]
    /// When the request reader of each server of the sample-identity mapping was first
    /// seen matched, by its GUID.
    private var firstSeen: [[UInt8]: ContinuousClock.Instant] = [:]

    /// How long a request that cannot name its reply reader waits after the request
    /// reader of a server of the sample-identity mapping was first seen matched.
    ///
    /// Such a server holds its reply until its reply writer has matched the reader the
    /// request names in its own related sample identity, as a client of
    /// `rmw_fastrtps_cpp` does. A stock CycloneDDS cannot send that, the server then
    /// answers at once, and a reply written before the match is never sent. Discovery
    /// tells the server of our writer and of our reader in two messages that it can get
    /// in either order, so a request made the moment discovery let it through can be
    /// answered too early: 3 of 900 first calls of a new participant were lost that way
    /// (Lyrical, one machine, a unicast peer), none of 1,200 with this wait.
    static let settleTime: Duration = .milliseconds(200)

    init(client: any DDSClientProtocol, headerGuid: [UInt8]) {
        self.client = client
        self.headerGuid = headerGuid
    }

    /// Notes the reader the replies come to, which a request to a server of the
    /// sample-identity mapping names where CycloneDDS can send it.
    func attach(replyReader: any DDSReaderHandle) {
        let guid = client.readerGUID(replyReader)
        lock.lock()
        replyReaderGUID = guid
        lock.unlock()
    }

    /// Writes `requestCDR` (a CDR body behind its 4-byte encapsulation header) on
    /// `writer` and returns the reply's CDR, in the same form. `timeout` is how long the
    /// reply may take; the settle time of a first request (see `settleTime`) comes before
    /// it.
    func call(writer: any DDSWriterHandle, requestCDR: Data, timeout: Duration) async throws -> Data {
        let servers = client.matchedSubscriptions(writer: writer)
        let mapping = try DDSRequestMapping.ofServers(requestReaders: servers)
        let key = nextKey()
        switch mapping {
        case .requestHeader:
            let id = RMWRequestId(writerGuid: headerGuid, sequenceNumber: key)
            let wire = SampleIdentityPrefix.encode(requestId: id, userCDR: requestCDR)
            return try await pending.awaitReply(seq: key, timeout: timeout) {
                try self.client.writeRawCDR(writer: writer, data: wire, timestamp: 0)
            }
        case .sampleIdentity:
            guard let guid = client.writerGUID(writer) else { throw TransportError.sessionClosed }
            setRequestWriterGUID(guid)
            // The request names the reader that waits for the reply, so that the server
            // holds the reply until it has matched that reader. Where CycloneDDS cannot
            // send that, a first request waits instead.
            let waitingReader = replyReaderIdentity()
            if waitingReader == nil {
                let settling = timeToSettle(servers)
                if settling > .zero { try await Task.sleep(for: settling) }
            }
            // A call that ends without its reply (timeout, cancel, failed write) leaves
            // its sequence number behind otherwise.
            defer { forget(key: key) }
            return try await pending.awaitReply(seq: key, timeout: timeout) {
                // The data is the request alone. The number is filed before the sample
                // can reach the server, so the reply always finds it.
                try self.client.writeRawCDR(
                    writer: writer, data: requestCDR, timestamp: 0, related: waitingReader
                ) { sequenceNumber in
                    self.file(sequenceNumber: sequenceNumber, key: key)
                }
            }
        }
    }

    /// Notes the servers `writer` is matched with, so that a call that follows later does
    /// not wait for them to settle again. For `waitForService`.
    func noteServers(writer: any DDSWriterHandle) {
        _ = timeToSettle(client.matchedSubscriptions(writer: writer))
    }

    /// Called from the DDS reader thread with each sample of the reply reader.
    func handleReply(data: Data, info: DDSSampleInfo) {
        if let identity = info.related {
            // A reply in the sample-identity mapping, to this client or to another one
            // of the service. Its data is the response alone.
            guard let key = takeKey(of: identity) else { return }
            Task { [pending] in
                await pending.resolve(seq: key, with: .success(data))
            }
            return
        }
        guard let (id, userCDR) = try? SampleIdentityPrefix.decode(wirePayload: data),
            id.writerGuid == headerGuid
        else { return }
        Task { [pending] in
            await pending.resolve(seq: id.sequenceNumber, with: .success(userCDR))
        }
    }

    /// Ends every waiting call with `error`.
    func failAll(_ error: Error) {
        Task { [pending] in
            await pending.failAll(error)
        }
    }

    // MARK: - State

    private func nextKey() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        lastKey += 1
        return lastKey
    }

    private func setRequestWriterGUID(_ guid: [UInt8]) {
        lock.lock()
        requestWriterGUID = guid
        lock.unlock()
    }

    /// How long until every server of the sample-identity mapping among `servers` has been
    /// matched for `settleTime`. Forgets the servers that are gone.
    private func timeToSettle(_ servers: [DDSDiscoveredEndpoint]) -> Duration {
        let now = ContinuousClock.now
        let guids = servers.filter(DDSRequestMapping.readsSampleIdentity).map(\.endpointGUID)
        lock.lock()
        defer { lock.unlock() }
        firstSeen = firstSeen.filter { guids.contains($0.key) }
        var longest: Duration = .zero
        for guid in guids {
            let seen = firstSeen[guid] ?? now
            firstSeen[guid] = seen
            longest = max(longest, seen + Self.settleTime - now)
        }
        return longest
    }

    private func file(sequenceNumber: Int64, key: Int64) {
        lock.lock()
        keyBySequenceNumber[sequenceNumber] = key
        lock.unlock()
    }

    /// What a request carries to name the reader that waits for its reply, or `nil` where
    /// that cannot be sent: the reader's GUID with no sequence number, as
    /// `rmw_fastrtps_cpp` sends it.
    private func replyReaderIdentity() -> DDSSampleIdentity? {
        guard client.writesRelatedIdentity else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return replyReaderGUID.map {
            DDSSampleIdentity(writerGUID: $0, sequenceNumber: DDSSampleIdentity.unknownSequenceNumber)
        }
    }

    private func takeKey(of identity: DDSSampleIdentity) -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        // A server names the request by the reader the request named, or else by the
        // request's writer (`rmw_fastrtps_cpp` accepts either as well).
        guard identity.writerGUID == requestWriterGUID || identity.writerGUID == replyReaderGUID else { return nil }
        return keyBySequenceNumber.removeValue(forKey: identity.sequenceNumber)
    }

    private func forget(key: Int64) {
        lock.lock()
        keyBySequenceNumber = keyBySequenceNumber.filter { $0.value != key }
        lock.unlock()
    }
}

// MARK: - Server side

/// A request as a server took it off its request reader: the request alone, and what
/// names it, which the reply has to carry so that the client pairs the two.
struct DDSServedRequest: Equatable {
    enum Name: Equatable {
        /// The header mapping (`rmw_cyclonedds_cpp`): the header in front of the request's
        /// data, which goes in front of the reply's data.
        case requestHeader(RMWRequestId)
        /// The sample-identity mapping (`rmw_fastrtps_cpp`): what the reply carries as its
        /// related sample identity. The GUID is the one of the reader the request named
        /// and the sequence number the one of the request's sample; a client of
        /// `rmw_fastrtps_cpp` takes a reply that names its reader or its writer.
        case sampleIdentity(DDSSampleIdentity)
    }

    /// The request's CDR body behind its 4-byte encapsulation header.
    let requestCDR: Data
    let name: Name

    /// Reads a sample of a request reader, or returns `nil` for one that is no request.
    ///
    /// A request of `rmw_fastrtps_cpp` is known by the related sample identity it
    /// carries, which names the reader that waits for the reply (every such client since
    /// Foxy sends it). Its data is the request alone; read as the header mapping, its
    /// first 16 bytes would be taken for the header and every field read 16 bytes off.
    init?(data: Data, info: DDSSampleInfo) {
        if let waitingReader = info.related {
            guard let sequenceNumber = info.sequenceNumber, data.count >= 4,
                waitingReader.writerGUID.contains(where: { $0 != 0 })
            else { return nil }
            requestCDR = data
            name = .sampleIdentity(
                DDSSampleIdentity(writerGUID: waitingReader.writerGUID, sequenceNumber: sequenceNumber))
        } else {
            guard let (id, userCDR) = try? SampleIdentityPrefix.decode(wirePayload: data) else { return nil }
            requestCDR = userCDR
            name = .requestHeader(id)
        }
    }
}

/// The server side of one DDS service: reads each request in the mapping it came in and
/// writes its reply in the same one.
final class DDSReplyExchange: @unchecked Sendable {
    private let client: any DDSClientProtocol
    private let lock = NSLock()
    /// The reply readers of clients of the sample-identity mapping that the reply writer
    /// was seen matched with, by their GUIDs.
    private var matchedReaders: Set<[UInt8]> = []

    /// How long a reply in the sample-identity mapping waits for the reply writer to
    /// match the reader that waits for it, and how often it looks. A reply written
    /// before the match is never sent, and a request can arrive before it: the client's
    /// request writer and reply reader are discovered in two messages. The same wait as
    /// `rmw_fastrtps_cpp`'s (`check_for_subscription`).
    static let readerMatchTimeout: Duration = .milliseconds(100)
    static let readerMatchInterval: Duration = .milliseconds(10)

    init(client: any DDSClientProtocol) {
        self.client = client
    }

    /// The request in a sample of the request reader, or `nil` for a sample to drop: one
    /// that is no request, and a request in the sample-identity mapping where the reply
    /// could not be written (a stock CycloneDDS cannot send a related sample identity).
    /// Such a request is not served at all, so that nothing runs whose outcome the
    /// client never hears of.
    func take(data: Data, info: DDSSampleInfo) -> DDSServedRequest? {
        guard let request = DDSServedRequest(data: data, info: info) else { return nil }
        if case .sampleIdentity = request.name, !client.writesRelatedIdentity { return nil }
        return request
    }

    /// Writes `replyCDR` (a CDR body behind its 4-byte encapsulation header) on `writer`
    /// as the reply to `request`.
    func reply(_ replyCDR: Data, to request: DDSServedRequest, writer: any DDSWriterHandle) async throws {
        switch request.name {
        case .requestHeader(let id):
            let wire = SampleIdentityPrefix.encode(requestId: id, userCDR: replyCDR)
            try client.writeRawCDR(writer: writer, data: wire, timestamp: 0)
        case .sampleIdentity(let identity):
            await waitForReader(identity.writerGUID, of: writer)
            try client.writeRawCDR(writer: writer, data: replyCDR, timestamp: 0, related: identity, willWrite: nil)
        }
    }

    /// Returns once `writer` is matched with the reader `guid`, or after
    /// `readerMatchTimeout`: the reply is written all the same then, as it reaches a
    /// reader that matches while the write is under way.
    private func waitForReader(_ guid: [UInt8], of writer: any DDSWriterHandle) async {
        let deadline = ContinuousClock.now + Self.readerMatchTimeout
        while !isMatched(guid, with: writer), ContinuousClock.now < deadline {
            guard (try? await Task.sleep(for: Self.readerMatchInterval)) != nil else { return }
        }
    }

    private func isMatched(_ guid: [UInt8], with writer: any DDSWriterHandle) -> Bool {
        lock.lock()
        let known = matchedReaders.contains(guid)
        lock.unlock()
        if known { return true }
        let readers = Set(client.matchedSubscriptions(writer: writer).map(\.endpointGUID))
        lock.lock()
        // The readers that are gone are forgotten here, so the set stays as small as the
        // list of clients.
        matchedReaders = readers
        lock.unlock()
        return readers.contains(guid)
    }
}
