// ZenohTransportSession+Graph.swift
// The graph of a wire Zenoh session: the endpoints rmw_zenoh_cpp announces.

import Foundation
import SwiftROS2Wire

extension ZenohTransportSession: TopicGraphSession {
    /// Every publisher of the domain, read from the `MP` liveliness tokens.
    ///
    /// One liveliness query per call on `@ros2_lv/<domain>/*/*/*/MP/**`, answered by the
    /// router, merged with the session's own publisher tokens and deduplicated by token.
    /// Tokens that do not parse are skipped. A call waits at most
    /// ``graphLimits``'s deadline and either returns the full answer or throws; see
    /// ``ZenohGraphLimits`` for the single flight and the stalled-query budget.
    ///
    /// - Throws: ``TransportError/notConnected`` when the session is closed or has lost
    ///   its router; ``TransportError/sessionUnhealthy(_:)`` when the router does not
    ///   answer in time, the query fails, a timed-out query is still pending, or the
    ///   session is graph-stalled.
    package func publisherEndpoints() async throws -> [GraphTopicEndpoint] {
        let (config, codec) = try openState()
        let keyExpr = codec.makePublisherLivelinessQuery(domainId: config.domainId)
        return try await tokens(keyExpr, through: publisherQueries).compactMap { token in
            ZenohWireCodec.parsePublisherToken(token).map(GraphTopicEndpoint.init(zenohToken:))
        }
    }

    /// Every publisher, subscription and service server of the domain, read from the
    /// liveliness tokens of all its entities.
    ///
    /// One liveliness query per call, on `@ros2_lv/<domain>/**`, the key rmw_zenoh_cpp
    /// itself subscribes to. Otherwise as ``publisherEndpoints()``, with a single flight
    /// and a stalled-query budget of its own.
    package func graphSnapshot() async throws -> GraphSnapshot {
        let (config, codec) = try openState()
        let keyExpr = codec.makeGraphLivelinessQuery(domainId: config.domainId)
        let entities = try await tokens(keyExpr, through: snapshotQueries)
            .compactMap(ZenohWireCodec.parseEntityToken)
        return GraphSnapshot(
            publishers: entities.compactMap(\.publisher).map(GraphTopicEndpoint.init(zenohToken:)),
            subscriptions: entities.compactMap(\.subscription).map(GraphTopicEndpoint.init(zenohToken:)),
            serviceServers: entities.compactMap(GraphServiceServer.init(zenohEntity:)))
    }

    /// The tokens the router lists for `keyExpr` and the session's own, each once.
    private func tokens(_ keyExpr: String, through queries: ZenohGraphQueries) async throws -> Set<String> {
        let timeoutMs = graphLimits.deadline.zenohQueryTimeoutMs
        let client = self.client
        let remote = try await queries.tokens { onReply, onFinish in
            try client.livelinessGet(
                keyExpr: keyExpr,
                timeoutMs: timeoutMs,
                handler: { result in
                    if case .success(let sample) = result { onReply(sample.keyExpr) }
                },
                onFinish: onFinish)
        }
        return Set(remote).union(ownTokens.snapshot)
    }
}

extension GraphTopicEndpoint {
    init(zenohToken info: ZenohTopicTokenInfo) {
        self.init(
            topicName: info.topicName,
            typeName: info.typeName,
            reliability: info.reliability == .reliable ? .reliable : .bestEffort,
            durability: info.durability == .transientLocal ? .transientLocal : .volatile,
            nodeName: info.nodeName,
            nodeNamespace: info.nodeNamespace,
            typeHash: info.typeHash)
    }
}

extension GraphServiceServer {
    /// The service server `entity` announces, or `nil` when it is of another kind.
    init?(zenohEntity entity: ZenohEntityToken) {
        guard entity.kind == .serviceServer, let endpoint = entity.endpoint else { return nil }
        self.init(
            serviceName: endpoint.name,
            typeName: endpoint.typeName,
            nodeName: entity.nodeName,
            nodeNamespace: entity.nodeNamespace,
            typeHash: endpoint.typeHash)
    }
}
