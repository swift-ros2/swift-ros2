// RawClient.swift
// Service clients that send and return serialized messages, for services whose type the app
// does not have.

import Foundation
import SwiftROS2Transport

/// A client of a service known by the name of its type, made by
/// ``ROS2Node/createRawClient(name:typeName:typeHash:qos:)``.
///
/// The request and the response are CDR bytes with their 4-byte encapsulation header. Nothing
/// checks that they are messages of the service's type.
public final class ROS2RawClient: @unchecked Sendable, NodeEntity {
    /// The type name the client was created with, for example `std_srvs/srv/Trigger`.
    public let typeName: String

    private let transport: any TransportClient
    private let lock = NSLock()
    private var closed = false

    /// The absolute name of the service.
    public var name: String { transport.name }

    /// Whether the client is still active.
    public var isActive: Bool { !isClosed && transport.isActive }

    private var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    init(transport: any TransportClient, typeName: String) {
        self.transport = transport
        self.typeName = typeName
    }

    /// Waits until a server of the service is reachable, or throws a ``ServiceError`` when
    /// `timeout` passes without one: `serviceUnavailable` on wire Zenoh, `timeout` on the
    /// others.
    public func waitForService(timeout: Duration) async throws {
        do {
            try await transport.waitForService(timeout: timeout)
        } catch {
            throw ServiceError.mapping(error)
        }
    }

    /// Sends `request` and returns the bytes of the response.
    ///
    /// - Throws: A ``ServiceError``: `requestEncodingFailed` for a `request` too short to have
    ///   an encapsulation header, otherwise what ``ROS2Client/call(_:timeout:)`` throws when a
    ///   call fails. A server that cannot read the request may not answer at all: `timeout`.
    public func call(_ request: Data, timeout: Duration) async throws -> Data {
        guard !isClosed else { throw ServiceError.clientClosed }
        guard request.count >= 4 else {
            throw ServiceError.requestEncodingFailed("the request has no CDR encapsulation header")
        }
        do {
            return try await transport.call(requestCDR: request, timeout: timeout)
        } catch {
            throw ServiceError.mapping(error)
        }
    }

    /// Cancels the client, closing the underlying transport handle.
    public func cancel() {
        try? closeEntity()
    }

    var nodeEntityKind: NodeEntityKind { .client }
    let membership = EntityMembership()

    func closeEntity() throws {
        lock.lock()
        let wasClosed = closed
        closed = true
        lock.unlock()
        guard !wasClosed else { return }
        try? transport.close()
        membership.end()
    }
}
