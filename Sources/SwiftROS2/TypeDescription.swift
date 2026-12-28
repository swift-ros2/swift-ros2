// TypeDescription.swift
// Asking a node for the definition of a type.

import Foundation
import TypeDescriptionInterfaces

extension ROS2Node {
    /// Asks a node for the definition of one of the types it uses, through its
    /// `get_type_description` service.
    ///
    /// From Jazzy on, a node answers for the types of its publishers, subscriptions, services
    /// and clients, unless it was started with the service turned off. On wire DDS a node on
    /// `rmw_cyclonedds_cpp` or on `rmw_fastrtps_cpp` can be asked, as with every service. Take
    /// the name, the hash and the node from an endpoint of ``ROS2Context/graph()``: a node looks
    /// its types up by the hash alone, so a hash of another version of the type is refused.
    ///
    /// ```swift
    /// let topic = graph.topics[0], publisher = topic.publishers[0]
    /// if let typeHash = publisher.typeHash {
    ///     let answer = try await node.typeDescription(
    ///         of: topic.typeName, typeHash: typeHash,
    ///         fromNode: publisher.nodeName, namespace: publisher.nodeNamespace)
    /// }
    /// ```
    ///
    /// The answer comes from the network. `SwiftROS2Dynamic` of swift-ros2-rosidl makes a type
    /// from it that reads and writes messages, and refuses one that would exhaust the app.
    ///
    /// - Parameters:
    ///   - typeName: The type, as `package/msg/Name`, `package/srv/Name` or `package/action/Name`.
    ///   - typeHash: Its hash (`RIHS01_…`). Of a service or an action it is the hash of the
    ///     service, not that of its request or response.
    ///   - nodeName: The name of the node to ask.
    ///   - namespace: Its namespace.
    ///   - timeout: How long to wait for the node, from finding its service to its answer.
    /// - Returns: The node's answer: the definition of the type and of every type in it, and
    ///   the source text of each.
    /// - Throws: A ``ServiceError``: `serviceUnavailable` when the node has no such service or is
    ///   not there, `handlerFailed` with the node's reason when it does not know the type, and
    ///   `timeout`. ``TransportError/unsupportedFeature(_:)`` on RCL.
    public func typeDescription(
        of typeName: String, typeHash: String, fromNode nodeName: String, namespace: String = "/",
        timeout: Duration = .seconds(3)
    ) async throws -> GetTypeDescriptionSrv.Response {
        let deadline = ContinuousClock.now + timeout
        let service = "\(namespace.hasSuffix("/") ? namespace : namespace + "/")\(nodeName)/get_type_description"
        let client = ROS2Client<GetTypeDescriptionSrv>(
            transport: try makeTransportClient(
                name: service, typeInfo: GetTypeDescriptionSrv.typeInfo(for: context.distro), qos: .servicesDefault),
            distro: context.distro)
        defer { client.cancel() }
        do {
            try await client.waitForService(timeout: timeout)
        } catch ServiceError.timeout {
            throw ServiceError.serviceUnavailable(service)
        }
        let response = try await client.call(
            GetTypeDescriptionSrv.Request(typeName: typeName, typeHash: typeHash, includeTypeSources: true),
            timeout: max(.zero, deadline - .now))
        guard response.successful else { throw ServiceError.handlerFailed(response.failureReason) }
        return response
    }
}
