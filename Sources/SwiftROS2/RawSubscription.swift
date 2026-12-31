// RawSubscription.swift
// Subscriptions that deliver serialized messages, for topics whose type the app does not have.

import Foundation
import SwiftROS2CDR
import SwiftROS2Transport

/// One serialized message, as its sender wrote it.
public struct ROS2RawMessage: Sendable {
    /// The CDR bytes, with their 4-byte encapsulation header.
    public let data: Data
    /// When swift-ros2 received the message, before it waited in any queue of the app. The
    /// cached messages a transient-local subscription gets on wire Zenoh carry the time they
    /// were delivered.
    public let receivedAt: ContinuousClock.Instant
    /// The distribution whose schemas ``decode(as:)`` reads: the context's.
    public let distro: ROS2Distro

    /// Creates a message, for example in an app's tests.
    public init(data: Data, receivedAt: ContinuousClock.Instant, distro: ROS2Distro) {
        self.data = data
        self.receivedAt = receivedAt
        self.distro = distro
    }

    /// The number of bytes in ``data``.
    public var size: Int { data.count }

    /// Decodes the message as `M`, on the caller's thread.
    ///
    /// Nothing checks that the message is an `M`: CDR carries no type name, and bytes of
    /// another type can decode into nonsense. Throws a `CDRDecodingError` when they do not
    /// decode.
    public func decode<M: CDRDecodable>(as type: M.Type) throws -> M {
        try M(from: CDRDecoder(data: data, distro: distro))
    }
}

/// A subscription that delivers serialized messages, made by
/// ``ROS2Node/createRawSubscription(topic:typeName:typeHash:qos:options:handler:)``.
public final class ROS2RawSubscription: @unchecked Sendable, NodeEntity {
    /// The absolute name of the topic.
    public let topic: String
    /// The type name the subscription was created with, for example `sensor_msgs/msg/Image`.
    public let typeName: String

    private let distro: ROS2Distro
    private let lock = NSLock()
    private var handler: (@Sendable (ROS2RawMessage) -> Void)?
    private var transportSubscriber: (any TransportSubscriber)?

    init(
        topic: String, typeName: String, distro: ROS2Distro, handler: @escaping @Sendable (ROS2RawMessage) -> Void
    ) {
        self.topic = topic
        self.typeName = typeName
        self.distro = distro
        self.handler = handler
    }

    /// Cancels the subscription: drops the handler and closes the transport subscriber. It
    /// behaves as ``ROS2Subscription/cancel()`` of a ``SubscriptionDelivery/stream``
    /// subscription, on wire Zenoh and on RCL too.
    public func cancel() {
        lock.lock()
        handler = nil
        let subscriber = transportSubscriber
        lock.unlock()
        try? subscriber?.close()
        membership.end()
    }

    // Internal: called by the transport with each payload, on its receive thread.
    func receivePayload(_ data: Data) {
        let receivedAt = ContinuousClock.now
        lock.lock()
        let handler = handler
        lock.unlock()
        handler?(ROS2RawMessage(data: data, receivedAt: receivedAt, distro: distro))
    }

    func setTransportSubscriber(_ subscriber: any TransportSubscriber) {
        lock.lock()
        transportSubscriber = subscriber
        lock.unlock()
    }

    var nodeEntityKind: NodeEntityKind { .subscription }
    let membership = EntityMembership()

    func closeEntity() throws {
        cancel()
    }
}
