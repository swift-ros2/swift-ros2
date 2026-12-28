// DDSRequestExchange.swift
// The client side of one DDS service: a request in the mapping the server's RMW
// reads, and each reply paired with its request.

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
    /// The requests written in the sample-identity mapping that wait for a reply: the
    /// RTPS sequence number of each, and its key in `pending`.
    private var keyBySequenceNumber: [Int64: Int64] = [:]

    init(client: any DDSClientProtocol, headerGuid: [UInt8]) {
        self.client = client
        self.headerGuid = headerGuid
    }

    /// Writes `requestCDR` (a CDR body behind its 4-byte encapsulation header) on
    /// `writer` and returns the reply's CDR, in the same form.
    func call(writer: any DDSWriterHandle, requestCDR: Data, timeout: Duration) async throws -> Data {
        let mapping = try DDSRequestMapping.ofServers(requestReaders: client.matchedSubscriptions(writer: writer))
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
            // A call that ends without its reply (timeout, cancel, failed write) leaves
            // its sequence number behind otherwise.
            defer { forget(key: key) }
            return try await pending.awaitReply(seq: key, timeout: timeout) {
                // The data is the request alone. The number is filed before the sample
                // can reach the server, so the reply always finds it.
                try self.client.writeRawCDR(writer: writer, data: requestCDR, timestamp: 0) { sequenceNumber in
                    self.file(sequenceNumber: sequenceNumber, key: key)
                }
            }
        }
    }

    /// Called from the DDS reader thread with each sample of the reply reader.
    func handleReply(data: Data, identity: DDSSampleIdentity?) {
        if let identity {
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

    private func file(sequenceNumber: Int64, key: Int64) {
        lock.lock()
        keyBySequenceNumber[sequenceNumber] = key
        lock.unlock()
    }

    private func takeKey(of identity: DDSSampleIdentity) -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        guard identity.writerGUID == requestWriterGUID else { return nil }
        return keyBySequenceNumber.removeValue(forKey: identity.sequenceNumber)
    }

    private func forget(key: Int64) {
        lock.lock()
        keyBySequenceNumber = keyBySequenceNumber.filter { $0.value != key }
        lock.unlock()
    }
}
