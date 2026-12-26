// TopicGraphSession.swift
// The seam the umbrella's graph calls read a session through.

import Foundation

/// One publisher or subscription of the ROS graph as a transport sees it.
///
/// The values follow the graph's rules: names in ROS form; a reliability the transport
/// cannot read reported as `.bestEffort` for a publisher and `.reliable` for a
/// subscription, and a durability it cannot read as `.volatile`; an endpoint whose node is
/// unknown kept with ``unknownNodeName`` and ``unknownNodeNamespace``.
package struct GraphTopicEndpoint: Sendable, Equatable, Hashable {
    /// The node name `ros2 topic info -v` shows for an endpoint it cannot attribute.
    package static let unknownNodeName = "_NODE_NAME_UNKNOWN_"
    /// The node namespace `ros2 topic info -v` shows for an endpoint it cannot attribute.
    package static let unknownNodeNamespace = "_NODE_NAMESPACE_UNKNOWN_"

    /// The absolute ROS topic name, for example `/kachaka/mapping/map`.
    package let topicName: String
    /// The ROS type name, for example `nav_msgs/msg/OccupancyGrid`.
    package let typeName: String
    package let reliability: TransportQoS.Reliability
    package let durability: TransportQoS.Durability
    package let nodeName: String
    /// The absolute namespace of the node, `/` for the root namespace.
    package let nodeNamespace: String
    /// The type hash (`RIHS01_…`) the endpoint announces, or `nil` for none.
    package let typeHash: String?

    package init(
        topicName: String,
        typeName: String,
        reliability: TransportQoS.Reliability,
        durability: TransportQoS.Durability,
        nodeName: String,
        nodeNamespace: String,
        typeHash: String? = nil
    ) {
        self.topicName = topicName
        self.typeName = typeName
        self.reliability = reliability
        self.durability = durability
        self.nodeName = nodeName
        self.nodeNamespace = nodeNamespace
        self.typeHash = typeHash
    }
}

/// One service server of the ROS graph as a transport sees it. The names follow the
/// rules of ``GraphTopicEndpoint``.
package struct GraphServiceServer: Sendable, Equatable, Hashable {
    /// The absolute ROS service name, for example `/kachaka/dock`.
    package let serviceName: String
    /// The ROS type name, for example `std_srvs/srv/Trigger`.
    package let typeName: String
    package let nodeName: String
    /// The absolute namespace of the node, `/` for the root namespace.
    package let nodeNamespace: String
    /// The hash of the service type (`RIHS01_…`), or `nil` when the transport does not learn
    /// it. Never the hash of the request or the response.
    package let typeHash: String?

    package init(
        serviceName: String, typeName: String, nodeName: String, nodeNamespace: String, typeHash: String? = nil
    ) {
        self.serviceName = serviceName
        self.typeName = typeName
        self.nodeName = nodeName
        self.nodeNamespace = nodeNamespace
        self.typeHash = typeHash
    }
}

/// The endpoints of a ROS domain a session saw at one time, in any order. Grouping and
/// sorting are the caller's.
package struct GraphSnapshot: Sendable, Equatable {
    package let publishers: [GraphTopicEndpoint]
    package let subscriptions: [GraphTopicEndpoint]
    package let serviceServers: [GraphServiceServer]

    package init(
        publishers: [GraphTopicEndpoint] = [],
        subscriptions: [GraphTopicEndpoint] = [],
        serviceServers: [GraphServiceServer] = []
    ) {
        self.publishers = publishers
        self.subscriptions = subscriptions
        self.serviceServers = serviceServers
    }
}

/// A session that can read the graph of its ROS domain. A separate `package`
/// protocol, like ``NodeScopedSession``: `ROS2Context.graph()` and `topicGraph()`
/// downcast their session and report the graph as unsupported when the cast fails.
///
/// The wire Zenoh, wire DDS and RCL sessions conform.
package protocol TopicGraphSession: TransportSession {
    /// Every publisher of the domain the session can see, including the session's own,
    /// in any order. Grouping and sorting are the caller's.
    ///
    /// - Throws: ``TransportError/notConnected`` when the session is closed or lost,
    ///   ``TransportError/sessionUnhealthy(_:)`` when the graph cannot be read right now.
    func publisherEndpoints() async throws -> [GraphTopicEndpoint]

    /// Every publisher, subscription and service server of the domain the session can see,
    /// including the session's own, read at one time.
    ///
    /// Its publishers are those of ``publisherEndpoints()``, and it throws the same errors.
    func graphSnapshot() async throws -> GraphSnapshot
}
