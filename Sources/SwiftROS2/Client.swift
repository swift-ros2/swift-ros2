// Client.swift
// ROS 2 Service Client (typed wrapper around TransportClient)

import Foundation
import SwiftROS2CDR
import SwiftROS2Messages
import SwiftROS2Transport

/// ROS 2 service client for a specific ``ROS2ServiceType``.
///
/// Construct one via ``ROS2Node/createClient(_:name:qos:)``. Encodes the
/// typed request into CDR, calls the underlying transport, and decodes the
/// CDR response back into `S.Response`.
///
/// ```swift
/// let cli = try await node.createClient(TriggerSrv.self, name: "/trigger")
/// try await cli.waitForService(timeout: .seconds(2))
/// let resp = try await cli.call(.init(), timeout: .seconds(5))
/// ```
public final class ROS2Client<S: ROS2ServiceType>: @unchecked Sendable, NodeEntity {
    /// Sends and returns the bytes.
    private let raw: ROS2RawClient
    /// The distribution whose message schemas the request encoder and response decoder use.
    private let distro: ROS2Distro

    /// The service name supplied at construction.
    public var name: String { raw.name }

    /// Whether the client is still active.
    public var isActive: Bool { raw.isActive }

    init(transport: any TransportClient, distro: ROS2Distro) {
        raw = ROS2RawClient(transport: transport, typeName: S.typeInfo.serviceName)
        self.distro = distro
    }

    /// Wait until a matching service is reachable, or throw if `timeout` elapses.
    public func waitForService(timeout: Duration) async throws {
        try await raw.waitForService(timeout: timeout)
    }

    /// Send `request` and await the typed response.
    public func call(_ request: S.Request, timeout: Duration) async throws -> S.Response {
        // Encode the typed request into CDR.
        let requestCDR: Data
        do {
            let encoder = CDREncoder(distro: distro)
            encoder.writeEncapsulationHeader()
            try request.encode(to: encoder)
            requestCDR = encoder.getData()
        } catch {
            throw ServiceError.requestEncodingFailed(error.localizedDescription)
        }

        // Send and await reply.
        let responseCDR = try await raw.call(requestCDR, timeout: timeout)

        // Decode.
        do {
            let decoder = try CDRDecoder(data: responseCDR, distro: distro)
            return try S.Response(from: decoder)
        } catch {
            throw ServiceError.responseDecodingFailed(error.localizedDescription)
        }
    }

    /// Cancel the client, closing the underlying transport handle.
    public func cancel() {
        raw.cancel()
    }

    var nodeEntityKind: NodeEntityKind { .client }
    var membership: EntityMembership { raw.membership }

    func closeEntity() throws {
        try raw.closeEntity()
    }
}
