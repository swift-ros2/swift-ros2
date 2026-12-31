// DDSTransportSession+Service.swift
// Service Server / Client implementation for the DDS transport.
//
// rmw_cyclonedds_cpp pairs each service with two topics:
// - rq/<service>Request (client → server)
// - rr/<service>Reply   (server → client)
//
// The wire payload on each topic is `[CDR header (4) | RMWRequestId (16) | user CDR body]`.
// The 16-byte request header (`guid`, `seq`) is rmw_cyclonedds_cpp's
// `cdds_request_header_t`; the server echoes it verbatim, which is what
// correlates a reply to the original request.
//
// rmw_fastrtps_cpp has no such header: a reply names its request in the sample's inline
// QoS (see DDSRequestMapping). A client here calls a server of either mapping. A server
// here answers a client of rmw_fastrtps_cpp where CycloneDDS can send that inline QoS
// (DDSClientProtocol.writesRelatedIdentity), and drops its requests where it cannot.

import Foundation
import SwiftROS2Wire

extension DDSTransportSession {
    package func createServiceServer(
        name: String,
        serviceTypeName: String,
        requestTypeHash: String?,
        responseTypeHash: String?,
        qos: TransportQoS,
        handler: @escaping @Sendable (Data) async throws -> Data
    ) throws -> any TransportService {
        guard !name.isEmpty else {
            throw TransportError.invalidConfiguration("Service name cannot be empty")
        }
        guard !serviceTypeName.isEmpty else {
            throw TransportError.invalidConfiguration("Service type name cannot be empty")
        }

        lock.lock()
        guard isOpen else {
            lock.unlock()
            throw TransportError.notConnected
        }
        lock.unlock()

        let codec = DDSWireCodec()
        let names = codec.serviceTopicNames(serviceName: name, serviceTypeName: serviceTypeName)
        let cfg = bridgeQoS(from: qos)

        // Reply writer (server → client).
        let replyUserData = codec.userDataString(typeHash: responseTypeHash)
        let replyWriter = try client.createRawWriter(
            topicName: names.replyTopic,
            typeName: names.replyTypeName,
            qos: cfg,
            userData: replyUserData
        )

        let server = DDSTransportServiceServerImpl(
            client: client,
            replyWriter: replyWriter,
            replyTopic: names.replyTopic,
            name: name,
            handler: handler
        )

        // Request reader (client → server). Hand each incoming sample to the server.
        let requestUserData = codec.userDataString(typeHash: requestTypeHash)
        let requestReader: any DDSReaderHandle
        do {
            requestReader = try client.createRawReader(
                topicName: names.requestTopic,
                typeName: names.requestTypeName,
                qos: cfg,
                userData: requestUserData,
                identityHandler: { [weak server] data, _, info in
                    server?.handleIncomingRequest(data: data, info: info)
                }
            )
        } catch {
            client.destroyWriter(replyWriter)
            if let e = error as? DDSError {
                throw TransportError.subscriberCreationFailed(e.errorDescription ?? "\(e)")
            }
            throw error
        }
        server.attachRequestReader(requestReader)

        appendServiceServer(server)
        return server
    }

    package func createServiceClient(
        name: String,
        serviceTypeName: String,
        requestTypeHash: String?,
        responseTypeHash: String?,
        qos: TransportQoS
    ) throws -> any TransportClient {
        guard !name.isEmpty else {
            throw TransportError.invalidConfiguration("Service name cannot be empty")
        }
        guard !serviceTypeName.isEmpty else {
            throw TransportError.invalidConfiguration("Service type name cannot be empty")
        }

        lock.lock()
        guard isOpen else {
            lock.unlock()
            throw TransportError.notConnected
        }
        lock.unlock()

        let codec = DDSWireCodec()
        let names = codec.serviceTopicNames(serviceName: name, serviceTypeName: serviceTypeName)
        let cfg = bridgeQoS(from: qos)

        // Both client endpoints carry the same `clientid`, so an rmw_cyclonedds_cpp
        // server waits for its reply writer to match our reply reader before it
        // answers a request (see DDSClientServiceID).
        let clientId = DDSClientServiceID.make()

        // 8 random bytes: rmw_cyclonedds_cpp echoes `guid` verbatim and we only
        // use it to recognise our own replies.
        let writerGuid = Array(GIDManager.randomGid().prefix(RMWRequestId.guidByteCount))
        let serviceClient = DDSTransportServiceClientImpl(client: client, name: name, writerGuid: writerGuid)

        // Reply reader (server → client), before the request writer: a server on
        // rmw_fastrtps_cpp answers a request of ours without waiting for its reply writer to
        // match our reader, so it should hear of the reader first. Discovery announces
        // endpoints in the order they were made.
        let replyUserData = DDSClientServiceID.clientUserData(
            id: clientId, typeHashUserData: codec.userDataString(typeHash: responseTypeHash))
        let replyReader: any DDSReaderHandle
        do {
            replyReader = try client.createRawReader(
                topicName: names.replyTopic,
                typeName: names.replyTypeName,
                qos: cfg,
                userData: replyUserData,
                identityHandler: { [weak serviceClient] data, _, info in
                    serviceClient?.handleIncomingReply(data: data, info: info)
                }
            )
        } catch {
            if let e = error as? DDSError {
                throw TransportError.subscriberCreationFailed(e.errorDescription ?? "\(e)")
            }
            throw error
        }
        serviceClient.attachReplyReader(replyReader)

        // Request writer (client → server).
        let requestUserData = DDSClientServiceID.clientUserData(
            id: clientId, typeHashUserData: codec.userDataString(typeHash: requestTypeHash))
        do {
            serviceClient.attachRequestWriter(
                try client.createRawWriter(
                    topicName: names.requestTopic,
                    typeName: names.requestTypeName,
                    qos: cfg,
                    userData: requestUserData
                ))
        } catch {
            client.destroyReader(replyReader)
            throw error
        }

        appendServiceClient(serviceClient)
        return serviceClient
    }

    private func appendServiceClient(_ serviceClient: DDSTransportServiceClientImpl) {
        lock.lock()
        serviceClients.append(serviceClient)
        lock.unlock()
        serviceClient.membership.join { [weak self, weak serviceClient] in
            if let serviceClient { self?.remove(serviceClient, from: \.serviceClients) }
        }
    }

    // MARK: - Internal lock helpers

    private func appendServiceServer(_ server: DDSTransportServiceServerImpl) {
        lock.lock()
        serviceServers.append(server)
        lock.unlock()
        server.membership.join { [weak self, weak server] in
            if let server { self?.remove(server, from: \.serviceServers) }
        }
    }

    func takeAllServiceServers() -> [DDSTransportServiceServerImpl] {
        lock.lock()
        let out = serviceServers
        serviceServers.removeAll()
        lock.unlock()
        return out
    }

    func takeAllServiceClients() -> [DDSTransportServiceClientImpl] {
        lock.lock()
        let out = serviceClients
        serviceClients.removeAll()
        lock.unlock()
        return out
    }
}

// MARK: - DDS Transport Service Server

final class DDSTransportServiceServerImpl: TransportService, @unchecked Sendable {
    let membership = EntityMembership()
    private let client: any DDSClientProtocol
    private var replyWriter: (any DDSWriterHandle)?
    private var requestReader: (any DDSReaderHandle)?
    private let replyTopic: String
    package let name: String
    private let handler: @Sendable (Data) async throws -> Data
    private let exchange: DDSReplyExchange
    private let lock = NSLock()
    private var closed = false

    package var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        if closed { return false }
        return (replyWriter?.isActive ?? false) && (requestReader?.isActive ?? false)
    }

    init(
        client: any DDSClientProtocol,
        replyWriter: any DDSWriterHandle,
        replyTopic: String,
        name: String,
        handler: @escaping @Sendable (Data) async throws -> Data
    ) {
        self.client = client
        self.replyWriter = replyWriter
        self.replyTopic = replyTopic
        self.name = name
        self.handler = handler
        self.exchange = DDSReplyExchange(client: client)
    }

    func attachRequestReader(_ reader: any DDSReaderHandle) {
        lock.lock()
        requestReader = reader
        lock.unlock()
    }

    /// Called from the DDS reader thread. Reads the request in the mapping it came in,
    /// hands the user CDR to the user handler, and writes the reply in the same mapping.
    func handleIncomingRequest(data: Data, info: DDSSampleInfo) {
        // A sample that is no request, or one whose reply could not be written, is
        // dropped silently; the wire layer is best-effort.
        guard let request = exchange.take(data: data, info: info) else { return }

        let captured = (
            exchange: exchange, writer: replyWriterSnapshot(), topic: replyTopic, name: name,
            handler: handler
        )
        // Detached so the user handler runs on the global executor regardless
        // of the DDS reader thread's task-local context. Linux x86_64 / aarch64
        // under `swift test --parallel` had unstructured `Task { ... }`
        // starving here; detached scheduling clears the issue.
        Task.detached(priority: .userInitiated) { [captured, request] in
            do {
                let userReplyCDR = try await captured.handler(request.requestCDR)
                if let w = captured.writer {
                    try? await captured.exchange.reply(userReplyCDR, to: request, writer: w)
                }
            } catch {
                // User handler threw — best-effort drop. Future enhancement: surface as a
                // negative-ack reply once the wire format is finalized.
                _ = captured.name
            }
        }
    }

    private func replyWriterSnapshot() -> (any DDSWriterHandle)? {
        lock.lock()
        defer { lock.unlock() }
        return closed ? nil : replyWriter
    }

    package func close() throws {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        defer { membership.end() }
        closed = true
        let w = replyWriter
        let r = requestReader
        replyWriter = nil
        requestReader = nil
        lock.unlock()

        if let r = r {
            client.destroyReader(r)
        }
        if let w = w {
            client.destroyWriter(w)
        }
    }
}

// MARK: - DDS Transport Service Client

final class DDSTransportServiceClientImpl: TransportClient, @unchecked Sendable {
    let membership = EntityMembership()
    private let client: any DDSClientProtocol
    private var requestWriter: (any DDSWriterHandle)?
    private var replyReader: (any DDSReaderHandle)?
    package let name: String
    private let exchange: DDSRequestExchange
    private let lock = NSLock()
    private var closed = false

    package var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        if closed { return false }
        return (requestWriter?.isActive ?? false) && (replyReader?.isActive ?? false)
    }

    init(client: any DDSClientProtocol, name: String, writerGuid: [UInt8]) {
        self.client = client
        self.name = name
        self.exchange = DDSRequestExchange(client: client, headerGuid: writerGuid)
    }

    func attachRequestWriter(_ writer: any DDSWriterHandle) {
        lock.lock()
        requestWriter = writer
        lock.unlock()
    }

    func attachReplyReader(_ reader: any DDSReaderHandle) {
        lock.lock()
        replyReader = reader
        lock.unlock()
        exchange.attach(replyReader: reader)
    }

    /// Returns once the server is reachable both ways: our request writer has
    /// matched its request reader and our reply reader has matched its reply
    /// writer — the check rmw_cyclonedds_cpp's `rmw_service_server_is_available`
    /// makes. A request written before the request side matched is dropped by
    /// DDS, and a reply written before the reply side matched never arrives.
    package func waitForService(timeout: Duration) async throws {
        let matched = try await client.waitUntilMatched(timeout: timeout) {
            lock.lock()
            defer { lock.unlock() }
            guard !closed, let w = requestWriter, let r = replyReader else { return nil }
            return ([w], [r])
        }
        if !matched { throw TransportError.requestTimeout(timeout) }
        lock.lock()
        let writer = closed ? nil : requestWriter
        lock.unlock()
        if let writer { exchange.noteServers(writer: writer) }
    }

    package func call(requestCDR: Data, timeout: Duration) async throws -> Data {
        guard requestCDR.count >= 4 else {
            throw TransportError.invalidConfiguration("requestCDR missing 4-byte CDR encapsulation header")
        }

        lock.lock()
        let writerOpt = closed ? nil : requestWriter
        lock.unlock()
        guard let writer = writerOpt else {
            throw TransportError.sessionClosed
        }

        return try await exchange.call(writer: writer, requestCDR: requestCDR, timeout: timeout)
    }

    /// Called from the DDS reader thread.
    func handleIncomingReply(data: Data, info: DDSSampleInfo) {
        exchange.handleReply(data: data, info: info)
    }

    package func close() throws {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        defer { membership.end() }
        closed = true
        let w = requestWriter
        let r = replyReader
        requestWriter = nil
        replyReader = nil
        lock.unlock()

        exchange.failAll(TransportError.sessionClosed)

        if let r = r {
            client.destroyReader(r)
        }
        if let w = w {
            client.destroyWriter(w)
        }
    }
}
