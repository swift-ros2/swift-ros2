// ZenohWireCodec+Graph.swift
// Reading the ROS graph from rmw_zenoh liveliness tokens.

import Foundation

/// What a liveliness token of rmw_zenoh_cpp announces: one node, or one publisher,
/// subscription, service server or service client of a node, as
/// ``ZenohWireCodec/parseEntityToken(_:)`` reads it.
///
/// An action has no token of its own: its server and clients are the services and
/// topics under `<action>/_action/`.
package struct ZenohEntityToken: Sendable, Equatable {
    /// The entity tag, component 5 of a token.
    package enum Kind: String, Sendable, CaseIterable {
        case node = "NN"
        case publisher = "MP"
        case subscription = "MS"
        case serviceServer = "SS"
        case serviceClient = "SC"
    }

    /// The topic or service of an entity that is not a node.
    package struct Endpoint: Sendable, Equatable {
        /// The absolute topic or service name, for example `/kachaka/mapping/map`.
        package let name: String
        /// The ROS type name, for example `nav_msgs/msg/OccupancyGrid` or
        /// `std_srvs/srv/Trigger`.
        package let typeName: String
        /// The type hash (`RIHS01_…`), or `nil` when the token carries none: Humble's
        /// placeholder, or the hashless form of Jazzy and later.
        package let typeHash: String?
        /// `.reliable` only for an empty or `1` reliability field; of a subscription,
        /// `.bestEffort` only for a `2`.
        package let reliability: QoSPolicy.Reliability
        /// `.transientLocal` only for a `1` durability field.
        package let durability: QoSPolicy.Durability

        package init(
            name: String,
            typeName: String,
            typeHash: String?,
            reliability: QoSPolicy.Reliability,
            durability: QoSPolicy.Durability
        ) {
            self.name = name
            self.typeName = typeName
            self.typeHash = typeHash
            self.reliability = reliability
            self.durability = durability
        }
    }

    package let kind: Kind
    /// The name of the node, or of the node that owns the endpoint.
    package let nodeName: String
    /// The absolute namespace of that node, `/` for the root namespace.
    package let nodeNamespace: String
    /// `nil` for a node, and only for a node.
    package let endpoint: Endpoint?

    package init(kind: Kind, nodeName: String, nodeNamespace: String, endpoint: Endpoint?) {
        self.kind = kind
        self.nodeName = nodeName
        self.nodeNamespace = nodeNamespace
        self.endpoint = endpoint
    }

    /// The publisher this token announces, or `nil` when it is of another kind.
    package var publisher: ZenohTopicTokenInfo? { topicEndpoint(of: .publisher) }

    /// The subscription this token announces, or `nil` when it is of another kind.
    package var subscription: ZenohTopicTokenInfo? { topicEndpoint(of: .subscription) }

    private func topicEndpoint(of kind: Kind) -> ZenohTopicTokenInfo? {
        guard self.kind == kind, let endpoint else { return nil }
        return ZenohTopicTokenInfo(
            topicName: endpoint.name,
            typeName: endpoint.typeName,
            reliability: endpoint.reliability,
            durability: endpoint.durability,
            nodeName: nodeName,
            nodeNamespace: nodeNamespace,
            typeHash: endpoint.typeHash
        )
    }
}

/// One publisher or subscription announced by an `MP` or `MS` liveliness token, as
/// ``ZenohWireCodec/parseEntityToken(_:)`` reads it.
package struct ZenohTopicTokenInfo: Sendable, Equatable {
    /// The absolute topic name, for example `/kachaka/mapping/map`.
    package let topicName: String
    /// The ROS type name, for example `nav_msgs/msg/OccupancyGrid`.
    package let typeName: String
    /// As ``ZenohEntityToken/Endpoint/reliability``.
    package let reliability: QoSPolicy.Reliability
    /// `.transientLocal` only for a `1` durability field.
    package let durability: QoSPolicy.Durability
    /// The name of the node that owns the endpoint.
    package let nodeName: String
    /// The absolute namespace of that node, `/` for the root namespace.
    package let nodeNamespace: String
    /// As ``ZenohEntityToken/Endpoint/typeHash``.
    package let typeHash: String?

    package init(
        topicName: String,
        typeName: String,
        reliability: QoSPolicy.Reliability,
        durability: QoSPolicy.Durability,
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

extension ZenohWireCodec {
    /// The key expression a liveliness query uses to find every publisher (`MP` token)
    /// of the domain, on any session, node, topic, type, hash and QoS.
    package func makePublisherLivelinessQuery(domainId: Int) -> String {
        "@ros2_lv/\(domainId)/*/*/*/MP/**"
    }

    /// The key expression a liveliness query uses to find every token of the domain: the
    /// one rmw_zenoh_cpp subscribes to for its own graph.
    package func makeGraphLivelinessQuery(domainId: Int) -> String {
        "@ros2_lv/\(domainId)/**"
    }

    /// Read any liveliness token of rmw_zenoh_cpp, the layouts ``makeNodeLivelinessToken(domainId:sessionId:nodeId:nodeNamespace:nodeName:)``
    /// and ``makeEntityLivelinessToken(entityKind:domainId:sessionId:nodeId:entityId:nodeNamespace:nodeName:name:ddsTypeName:typeHash:qos:)``
    /// write:
    ///
    /// `@ros2_lv/<domain>/<zid>/<nid>/<eid>/NN/<enclave>/<ns>/<node>`
    ///
    /// `@ros2_lv/<domain>/<zid>/<nid>/<eid>/<MP|MS|SS|SC>/<enclave>/<ns>/<node>/<name>/<dds_type>[/<hash>]/<qos>`
    ///
    /// Parsing is positional. The namespace (index 7) and the topic or service name
    /// (index 9) are demangled (`%` becomes `/`), the node name is index 8, and the
    /// type (index 10) goes through ``TypeNameConverter/toROSTypeName(_:)``. Index 11 is
    /// the type hash when it starts with `RIHS01_` or is `TypeHashNotSupported`
    /// (Humble), and the QoS is index 12; otherwise index 11 is the QoS (the hashless
    /// form of Jazzy and later). Components after the last one named here are ignored,
    /// such as the `backends:…` that Lyrical adds for a type with an unbounded
    /// `uint8[]`.
    ///
    /// The QoS is `reliability:durability:history,depth:deadline:lifespan:liveliness`,
    /// where a field equal to rmw_zenoh's default is empty. An empty or `1`
    /// reliability is reliable and anything else best effort; a `1` durability is
    /// transient-local and anything else volatile, so a value this parser does not
    /// know never reports more than a publisher offers. A subscription's reliability is
    /// read the other way, reliable unless it is `2`: a value this parser does not know
    /// never reports less than the subscription asks for.
    ///
    /// Returns `nil` for a token of a kind this parser does not know, without a node
    /// name, and, except for a node, with fewer than 12 components, without a name or
    /// type, or whose QoS component does not split into those six `:` fields.
    package static func parseEntityToken(_ token: String) -> ZenohEntityToken? {
        let parts = token.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 9, parts[0] == "@ros2_lv",
            let kind = ZenohEntityToken.Kind(rawValue: String(parts[5])), !parts[8].isEmpty
        else { return nil }
        var endpoint: ZenohEntityToken.Endpoint?
        if kind != .node {
            guard let parsed = parseTokenEndpoint(parts, kind: kind) else { return nil }
            endpoint = parsed
        }
        return ZenohEntityToken(
            kind: kind, nodeName: String(parts[8]), nodeNamespace: demangle(parts[7]), endpoint: endpoint)
    }

    /// Read a publisher's liveliness token (`MP`), or `nil` for any other token and for
    /// one that ``parseEntityToken(_:)`` cannot read.
    package static func parsePublisherToken(_ token: String) -> ZenohTopicTokenInfo? {
        parseEntityToken(token)?.publisher
    }

    /// Components 9 and on of the token of an entity that is not a node.
    private static func parseTokenEndpoint(
        _ parts: [Substring], kind: ZenohEntityToken.Kind
    ) -> ZenohEntityToken.Endpoint? {
        guard parts.count >= 12 else { return nil }
        let isHashed = isTypeHashComponent(parts[11])
        let qosIndex = isHashed ? 12 : 11
        guard qosIndex < parts.count, let qos = parseTokenQoS(parts[qosIndex], kind: kind) else { return nil }
        let name = demangle(parts[9])
        guard name != "/", !parts[10].isEmpty else { return nil }
        let hasHash = isHashed && parts[11] != ROS2Distro.humble.typeHashPlaceholder
        return ZenohEntityToken.Endpoint(
            name: name,
            typeName: TypeNameConverter.toROSTypeName(String(parts[10])),
            typeHash: hasHash ? String(parts[11]) : nil,
            reliability: qos.reliability,
            durability: qos.durability
        )
    }

    /// Whether a token component is a type hash: `RIHS01_…`, or Humble's placeholder.
    private static func isTypeHashComponent(_ component: Substring) -> Bool {
        component.hasPrefix("RIHS01_") || component == ROS2Distro.humble.typeHashPlaceholder
    }

    /// The reliability and durability of a token's QoS component, or `nil` when it is
    /// not `reliability:durability:history,depth:deadline:lifespan:liveliness`.
    private static func parseTokenQoS(
        _ component: Substring, kind: ZenohEntityToken.Kind
    ) -> (reliability: QoSPolicy.Reliability, durability: QoSPolicy.Durability)? {
        let fields = component.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 6, fields[2].contains(",") else { return nil }
        let isReliable = kind == .subscription ? fields[0] != "2" : fields[0].isEmpty || fields[0] == "1"
        let durability: QoSPolicy.Durability = fields[1] == "1" ? .transientLocal : .volatile
        return (isReliable ? .reliable : .bestEffort, durability)
    }

    /// rmw_zenoh_cpp's `demangle_name`, normalized to an absolute name without empty
    /// segments: `%` becomes `/`, `%` alone is the root `/`.
    private static func demangle(_ mangled: Substring) -> String {
        "/" + mangled.split(separator: "%").joined(separator: "/")
    }
}
