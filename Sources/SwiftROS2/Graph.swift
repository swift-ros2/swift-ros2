// Graph.swift
// The graph of a context's ROS domain, read at one time.

import Foundation
import SwiftROS2Transport

/// One topic of the ROS graph that something subscribes to, with the subscriptions of one
/// type.
public struct SubscribedTopicInfo: Sendable, Equatable {
    /// The absolute topic name, for example `/initialpose`.
    public let name: String
    /// The ROS type name, for example `geometry_msgs/msg/PoseWithCovarianceStamped`. A
    /// topic subscribed to with two types appears as two `SubscribedTopicInfo` values with
    /// the same `name`.
    public let typeName: String
    /// Every known subscription to `name` with type `typeName`, never empty: its node and
    /// the QoS it asks for. Sorted as ``TopicInfo/publishers``.
    public let subscribers: [EndpointQoS]

    /// Creates a topic description, for tests and for callers that build a graph
    /// themselves.
    public init(name: String, typeName: String, subscribers: [EndpointQoS]) {
        self.name = name
        self.typeName = typeName
        self.subscribers = subscribers
    }
}

/// One service of the ROS graph, with the servers of one type.
public struct ServiceInfo: Sendable, Equatable {
    /// The node that owns one server.
    public struct Server: Sendable, Equatable {
        /// The name of the node, or `_NODE_NAME_UNKNOWN_` when the transport cannot
        /// attribute the server, as ``EndpointQoS/nodeName`` has it.
        public let nodeName: String
        /// The absolute namespace of that node (`/` for the root namespace), or
        /// `_NODE_NAMESPACE_UNKNOWN_` when the transport cannot attribute the server.
        public let nodeNamespace: String
        /// The hash of the service type's definition on that node (`RIHS01_` and 64
        /// hexadecimal digits), or `nil` when the transport does not learn it.
        ///
        /// Wire Zenoh knows it from Jazzy on. Over DDS a node announces it from Lyrical on:
        /// on Jazzy and Kilted only the hashes of the request and the response are announced,
        /// which say nothing of the service's. RCL does not report it.
        public let typeHash: String?

        /// Creates a server description, for tests and for callers that build a graph
        /// themselves.
        public init(nodeName: String, nodeNamespace: String) {
            self.init(nodeName: nodeName, nodeNamespace: nodeNamespace, typeHash: nil)
        }

        /// Creates a server description with the hash of the service type.
        public init(nodeName: String, nodeNamespace: String, typeHash: String?) {
            self.nodeName = nodeName
            self.nodeNamespace = nodeNamespace
            self.typeHash = typeHash
        }
    }

    /// The absolute service name, for example `/kachaka/dock`.
    public let name: String
    /// The ROS type name, for example `std_srvs/srv/Trigger`. A service served with two
    /// types appears as two `ServiceInfo` values with the same `name`.
    public let typeName: String
    /// Every known server of `name` with type `typeName`, never empty. Sorted by node
    /// namespace, node name and type hash.
    public let servers: [Server]

    /// Creates a service description, for tests and for callers that build a graph
    /// themselves.
    public init(name: String, typeName: String, servers: [Server]) {
        self.name = name
        self.typeName = typeName
        self.servers = servers
    }
}

/// What ``ROS2Context/graph()`` read of a ROS domain at one time.
///
/// Later releases add lists; the ones here keep their meaning, hidden names included.
public struct ROS2Graph: Sendable, Equatable {
    /// The published topics, exactly what ``ROS2Context/topicGraph()`` lists.
    public let topics: [TopicInfo]
    /// The topics that have at least one subscription, whether anything publishes them or
    /// not, one entry per name and type, sorted by name and then type.
    ///
    /// Hidden topics are listed, as in ``topics``: an action client subscribes to
    /// `/<action>/_action/feedback`. So are this context's own subscriptions; drop them by
    /// node name and namespace.
    public let subscribedTopics: [SubscribedTopicInfo]
    /// The services that have at least one server, one entry per name and type, sorted by
    /// name and then type.
    ///
    /// Hidden services are listed: a node's parameter services
    /// (`/<node>/get_parameters`) and an action's (`/<action>/_action/send_goal`). A name
    /// only a client asks for, which `ros2 service list` shows too, is not.
    public let services: [ServiceInfo]

    /// Creates a graph, for tests and for callers that build one themselves.
    public init(topics: [TopicInfo], subscribedTopics: [SubscribedTopicInfo], services: [ServiceInfo]) {
        self.topics = topics
        self.subscribedTopics = subscribedTopics
        self.services = services
    }
}

extension ROS2Context {
    /// Returns a snapshot of this context's ROS domain: the published topics, the subscribed
    /// ones and the services that have a server.
    ///
    /// ```swift
    /// let graph = try await context.graph()
    /// let triggers = graph.services.filter { $0.typeName == "std_srvs/srv/Trigger" }
    /// ```
    ///
    /// All lists come from one read, so they belong to the same moment. What
    /// ``topicGraph()`` says of its result holds for every list: this context's own
    /// endpoints are in it, the first seconds after the context opens can miss remote ones,
    /// and a remote endpoint that went away without saying so stays listed on wire DDS and
    /// RCL until its participant's lease expires. Poll; do not read an early empty list as
    /// "no services".
    ///
    /// Wire Zenoh asks the router for every endpoint of the domain on every call, which is
    /// a larger answer than ``topicGraph()``'s. A client that polls one of the two should
    /// poll only that one. RCL does not list a server it cannot attribute to a node.
    ///
    /// The call does not observe task cancellation, as ``topicGraph()`` does not.
    ///
    /// - Throws: What ``topicGraph()`` throws, in the same cases.
    public func graph() async throws -> ROS2Graph {
        guard let session = session as? any TopicGraphSession else {
            throw TransportError.unsupportedFeature("graph")
        }
        let snapshot = try await session.graphSnapshot()
        return ROS2Graph(
            topics: Self.topics(from: snapshot.publishers),
            subscribedTopics: Self.subscribedTopics(from: snapshot.subscriptions),
            services: Self.services(from: snapshot.serviceServers))
    }

    /// Groups `endpoints` as ``topics(from:)`` does the publishers.
    static func subscribedTopics(from endpoints: [GraphTopicEndpoint]) -> [SubscribedTopicInfo] {
        topics(from: endpoints).map {
            SubscribedTopicInfo(name: $0.name, typeName: $0.typeName, subscribers: $0.publishers)
        }
    }

    /// Groups `servers` by service name and type and sorts the groups and their servers,
    /// the shape ``ROS2Graph/services`` has on every transport.
    static func services(from servers: [GraphServiceServer]) -> [ServiceInfo] {
        struct Key: Hashable {
            let name: String
            let typeName: String
        }
        let groups = Dictionary(grouping: servers) { Key(name: $0.serviceName, typeName: $0.typeName) }
        return groups.map { key, members in
            ServiceInfo(
                name: key.name, typeName: key.typeName,
                servers: members.map {
                    ServiceInfo.Server(
                        nodeName: $0.nodeName, nodeNamespace: $0.nodeNamespace, typeHash: $0.typeHash)
                }
                .sorted {
                    ($0.nodeNamespace, $0.nodeName, $0.typeHash ?? "")
                        < ($1.nodeNamespace, $1.nodeName, $1.typeHash ?? "")
                })
        }
        .sorted { ($0.name, $0.typeName) < ($1.name, $1.typeName) }
    }
}
