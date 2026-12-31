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
    /// When the sender published the message, in nanoseconds since the Unix epoch by the clock of
    /// the sender's machine, or nil when it did not say. It is what `rmw` calls the source
    /// timestamp and rosbag2 records as the send time. Messages that a network held back arrive
    /// together but keep the distances they were sent at, and a cached message keeps the time it
    /// was first sent.
    public let sourceTimestamp: UInt64?
    /// The distribution whose schemas ``decode(as:)`` reads: the context's.
    public let distro: ROS2Distro

    /// Creates a message without a source timestamp, for example in an app's tests.
    public init(data: Data, receivedAt: ContinuousClock.Instant, distro: ROS2Distro) {
        self.init(data: data, receivedAt: receivedAt, sourceTimestamp: nil, distro: distro)
    }

    /// Creates a message, for example one read from a recording.
    public init(data: Data, receivedAt: ContinuousClock.Instant, sourceTimestamp: UInt64?, distro: ROS2Distro) {
        self.data = data
        self.receivedAt = receivedAt
        self.sourceTimestamp = sourceTimestamp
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

    // Internal: called by the transport with each payload and its source timestamp (0 for none),
    // on its receive thread.
    func receivePayload(_ data: Data, sourceTimestamp: UInt64) {
        let receivedAt = ContinuousClock.now
        lock.lock()
        let handler = handler
        lock.unlock()
        handler?(
            ROS2RawMessage(
                data: data, receivedAt: receivedAt, sourceTimestamp: sourceTimestamp == 0 ? nil : sourceTimestamp,
                distro: distro))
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
