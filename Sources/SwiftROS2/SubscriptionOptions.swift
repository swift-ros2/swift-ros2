// SubscriptionOptions.swift
// Settings of one subscription that are not QoS.

import SwiftROS2Transport

/// Settings of one subscription that are not QoS: no publisher sees them, and they do not
/// decide which publishers the subscription matches.
///
/// Pass it to ``ROS2Node/createSubscription(_:topic:qos:delivery:options:handler:)``.
public struct SubscriptionOptions: Sendable, Equatable {
    /// How long a transient-local subscription on wire Zenoh waits for what the topic's
    /// publishers have cached, for example a latched map. Zero or a negative time is taken as
    /// one millisecond.
    ///
    /// The subscription asks the publishers' caches once, when it is created. Until they have
    /// answered or this time is over, it holds what arrives live, so that the cached messages
    /// are delivered first; a cached message that arrives later is dropped, and nothing asks
    /// again. A large message over a slow network can need more than the default. A longer
    /// time costs nothing while every publisher answers; with one that does not, nothing is
    /// delivered until it is over.
    ///
    /// Wire DDS and RCL make no such query (the middleware delivers the cached messages by
    /// itself) and ignore it, as does a volatile subscription.
    public var historyTimeout: Duration

    /// Creates the options. The default waits 5 s, as every subscription without options does.
    public init(historyTimeout: Duration = .seconds(5)) {
        self.historyTimeout = historyTimeout
    }
}

extension SubscriptionOptions {
    var transportOptions: TransportSubscriberOptions {
        TransportSubscriberOptions(historyTimeout: historyTimeout)
    }
}
