// DDSClientProtocol.swift
// Protocol abstraction for DDS (CycloneDDS) C-FFI bridge
//
// `DDSTransportSession` talks to CycloneDDS through this protocol, so it does
// not depend on the C bridge directly and unit tests can drive it with a
// mock. `DDSClient` (SwiftROS2DDS) is the production implementation. The
// protocol is `package`, not an extension point for apps.

import Foundation

// MARK: - Handle Protocols

/// Handle to a DDS writer; `DDSClientProtocol.destroyWriter` closes it
package protocol DDSWriterHandle: AnyObject {
    var isActive: Bool { get }
}

/// Handle to a DDS reader; `DDSClientProtocol.destroyReader` closes it
package protocol DDSReaderHandle: AnyObject {
    var isActive: Bool { get }
}

// MARK: - DDS Configuration Types

/// DDS discovery mode
package enum DDSBridgeDiscoveryMode: Int32, Sendable {
    case multicast = 0
    case unicast = 1
    case hybrid = 2
}

/// DDS discovery configuration
package struct DDSBridgeDiscoveryConfig: Sendable {
    package let mode: DDSBridgeDiscoveryMode
    package let unicastPeers: [String]
    package let networkInterface: String?

    package init(mode: DDSBridgeDiscoveryMode, unicastPeers: [String] = [], networkInterface: String? = nil) {
        self.mode = mode
        self.unicastPeers = unicastPeers
        self.networkInterface = networkInterface
    }
}

/// DDS QoS configuration for the bridge
package struct DDSBridgeQoSConfig: Sendable {
    package enum Reliability: Int32, Sendable {
        case bestEffort = 0
        case reliable = 1
    }

    package enum Durability: Int32, Sendable {
        case volatile = 0
        case transientLocal = 1
    }

    package enum HistoryKind: Int32, Sendable {
        case keepLast = 0
        case keepAll = 1
    }

    package let reliability: Reliability
    package let durability: Durability
    package let historyKind: HistoryKind
    package let historyDepth: Int32

    package init(
        reliability: Reliability = .bestEffort,
        durability: Durability = .volatile,
        historyKind: HistoryKind = .keepLast,
        historyDepth: Int32 = 10
    ) {
        self.reliability = reliability
        self.durability = durability
        self.historyKind = historyKind
        self.historyDepth = historyDepth
    }
}

// MARK: - Discovery snapshot

/// What names one sample of a writer: the writer's GUID and the sequence number it
/// gave the sample. A service reply of `rmw_fastrtps_cpp` carries the identity of the
/// request it answers this way, beside its data (the related sample identity of
/// DDS-RPC, in the sample's inline QoS).
package struct DDSSampleIdentity: Sendable, Equatable {
    /// The writer's 16-byte GUID, the form `dds_get_guid` returns.
    package let writerGUID: [UInt8]
    package let sequenceNumber: Int64

    package init(writerGUID: [UInt8], sequenceNumber: Int64) {
        self.writerGUID = writerGUID
        self.sequenceNumber = sequenceNumber
    }
}

/// One writer or reader of the domain as CycloneDDS discovery lists it (the builtin
/// `DCPSPublication` and `DCPSSubscription` topics): the session's own endpoints, those of
/// other participants in the process, and remote ones.
package struct DDSDiscoveredEndpoint: Sendable, Equatable {
    /// The endpoint's reliability as discovered.
    package enum Reliability: Sendable, Equatable {
        case reliable
        case bestEffort
        /// The discovered QoS carries no reliability policy.
        case unknown
    }

    /// The endpoint's durability as discovered.
    package enum Durability: Sendable, Equatable {
        case volatile
        case transientLocal
        case transient
        case persistent
        /// The discovered QoS carries no durability policy.
        case unknown
    }

    /// The endpoint's 16-byte GUID, the form `dds_get_guid` returns and
    /// `ros_discovery_info` carries as a writer or reader gid.
    package let endpointGUID: [UInt8]
    /// The 16-byte GUID of the endpoint's participant.
    package let participantGUID: [UInt8]
    /// The DDS topic name, for example `rt/chatter`.
    package let topicName: String
    /// The DDS type name, for example `std_msgs::msg::dds_::String_`.
    package let typeName: String
    package let reliability: Reliability
    package let durability: Durability
    /// The endpoint's USER_DATA, `typehash=RIHS01_…;` among it from Jazzy on.
    package let userData: [UInt8]

    package init(
        endpointGUID: [UInt8],
        participantGUID: [UInt8],
        topicName: String,
        typeName: String,
        reliability: Reliability,
        durability: Durability,
        userData: [UInt8] = []
    ) {
        self.endpointGUID = endpointGUID
        self.participantGUID = participantGUID
        self.topicName = topicName
        self.typeName = typeName
        self.reliability = reliability
        self.durability = durability
        self.userData = userData
    }
}

/// What a session's participant has discovered in its domain at one moment.
package struct DDSDiscoverySnapshot: Sendable, Equatable {
    /// Every alive writer, in no particular order.
    package let publications: [DDSDiscoveredEndpoint]
    /// Every alive reader, in no particular order.
    package let subscriptions: [DDSDiscoveredEndpoint]
    /// The 16-byte GUIDs of every alive participant, read after the writers and readers, so
    /// the participant of every listed endpoint is listed.
    package let participantGUIDs: [[UInt8]]

    package init(
        publications: [DDSDiscoveredEndpoint] = [],
        subscriptions: [DDSDiscoveredEndpoint] = [],
        participantGUIDs: [[UInt8]] = []
    ) {
        self.publications = publications
        self.subscriptions = subscriptions
        self.participantGUIDs = participantGUIDs
    }
}

// MARK: - DDS Error

/// Errors from DDS operations
package enum DDSError: Error, LocalizedError {
    case sessionCreationFailed(String)
    case sessionDestructionFailed(String)
    case writerCreationFailed(String)
    case readerCreationFailed(String)
    case writeFailed(String)
    /// Reading the discovered endpoints from the builtin topics failed.
    case discoveryFailed(String)
    case notConnected
    case notAvailable

    package var errorDescription: String? {
        switch self {
        case .sessionCreationFailed(let msg): return "DDS session creation failed: \(msg)"
        case .sessionDestructionFailed(let msg): return "DDS session destruction failed: \(msg)"
        case .writerCreationFailed(let msg): return "DDS writer creation failed: \(msg)"
        case .readerCreationFailed(let msg): return "DDS reader creation failed: \(msg)"
        case .writeFailed(let msg): return "DDS write failed: \(msg)"
        case .discoveryFailed(let msg): return "DDS discovery read failed: \(msg)"
        case .notConnected: return "DDS session not connected"
        case .notAvailable: return "DDS transport not available"
        }
    }
}

// MARK: - DDS Client Protocol

/// Protocol for DDS session management
///
/// Consuming apps implement this by wrapping the CycloneDDS C bridge.
/// swift-ros2's `DDSTransportSession` uses this protocol to create
/// participants, writers, and publish CDR data.
package protocol DDSClientProtocol: AnyObject {
    /// Whether DDS transport is available (compiled with DDS_AVAILABLE)
    var isAvailable: Bool { get }

    /// Create a DDS session (participant + publisher)
    func createSession(domainId: Int32, discoveryConfig: DDSBridgeDiscoveryConfig) throws

    /// Destroy the DDS session
    func destroySession() throws

    /// Check if the session is connected
    func isConnected() -> Bool

    /// Get the session ID as a hex string
    func getSessionId() -> String?

    /// Create a raw CDR writer for a topic
    func createRawWriter(
        topicName: String,
        typeName: String,
        qos: DDSBridgeQoSConfig,
        userData: String?
    ) throws -> any DDSWriterHandle

    /// Write pre-serialized CDR data
    func writeRawCDR(
        writer: any DDSWriterHandle,
        data: Data,
        timestamp: UInt64
    ) throws

    /// Destroy a writer
    func destroyWriter(_ writer: any DDSWriterHandle)

    /// Number of subscriptions currently matched to `writer`, or `nil` when unknown.
    func publicationMatchedCount(writer: any DDSWriterHandle) -> Int?

    /// Create a raw CDR reader for a topic with a per-sample callback.
    ///
    /// - Parameters:
    ///   - topicName: Full DDS topic name (e.g. "rt/chatter").
    ///   - typeName: DDS type name in `::msg::dds_::Type_` form.
    ///   - qos: Reader QoS.
    ///   - userData: USER_DATA QoS string (e.g. "typehash=RIHS01_...;"), or `nil`.
    ///   - handler: Called with the raw CDR payload (including 4-byte XCDR header)
    ///     and the sample source timestamp (nanoseconds since Unix epoch; 0 if the
    ///     publisher did not supply one). Invoked on a CycloneDDS-owned background
    ///     thread — do not block or reentrantly destroy the reader from inside it.
    ///     The samples a transient-local reader receives while it is being created
    ///     (the caches of writers in this process) are passed to it after the client
    ///     has released its own lock, so the handler may call the client. That is
    ///     normally on the calling thread before this returns; if a listener call is
    ///     passing the reader's samples on at that moment, it is on that listener
    ///     thread instead. Never from two threads at once.
    func createRawReader(
        topicName: String,
        typeName: String,
        qos: DDSBridgeQoSConfig,
        userData: String?,
        handler: @escaping @Sendable (Data, UInt64) -> Void
    ) throws -> any DDSReaderHandle

    /// Destroy a reader. Blocks until any in-flight handler invocation completes.
    func destroyReader(_ reader: any DDSReaderHandle)

    /// Whether the given writer currently has any matched subscribers.
    ///
    /// Used by service clients (`waitForService`) to detect server availability.
    /// Conformers that wrap a real DDS bridge should return whatever
    /// `dds_get_publication_matched_status` reports; transports that cannot
    /// determine match state cheaply may keep the default behavior, which
    /// optimistically returns `true` so existing conformers continue to compile
    /// without changes.
    func isPublicationMatched(writer: any DDSWriterHandle) -> Bool

    /// Whether the given reader currently has any matched publications.
    ///
    /// Used by service and action clients (`waitForService` /
    /// `waitForActionServer`) together with ``isPublicationMatched(writer:)``:
    /// a server is only reachable once its reply writer has matched the
    /// client's reply reader too, the same pair of checks as
    /// rmw_cyclonedds_cpp's `rmw_service_server_is_available`. CycloneDDS-backed
    /// conformers return what `dds_get_subscription_matched_status` reports;
    /// the default optimistically returns `true`.
    func isSubscriptionMatched(reader: any DDSReaderHandle) -> Bool

    /// The session participant's 16-byte DDS GUID, or `nil` when unknown.
    ///
    /// `ros_discovery_info` carries it as the participant gid. Without it the
    /// session does not announce its nodes.
    func participantGUID() -> [UInt8]?

    /// The writer's 16-byte DDS endpoint GUID, or `nil` when unknown.
    func writerGUID(_ writer: any DDSWriterHandle) -> [UInt8]?

    /// The reader's 16-byte DDS endpoint GUID, or `nil` when unknown.
    func readerGUID(_ reader: any DDSReaderHandle) -> [UInt8]?

    /// Every writer, reader and participant the session's participant has discovered in its
    /// domain, read from the builtin `DCPSPublication`, `DCPSSubscription` and
    /// `DCPSParticipant` topics.
    ///
    /// Blocks briefly on the builtin readers; call it off the cooperative pool. The
    /// default returns an empty snapshot, so conformers without discovery access list
    /// nothing.
    ///
    /// - Throws: ``DDSError/notConnected`` when there is no session.
    func discoverySnapshot() throws -> DDSDiscoverySnapshot

    /// `createRawReader` whose handler also gets each sample's related sample identity,
    /// or `nil` for a sample without one: the reader of a service's replies, which
    /// `rmw_fastrtps_cpp` pairs with their requests this way. The default passes `nil`
    /// for every sample.
    func createRawReader(
        topicName: String,
        typeName: String,
        qos: DDSBridgeQoSConfig,
        userData: String?,
        identityHandler: @escaping @Sendable (Data, UInt64, DDSSampleIdentity?) -> Void
    ) throws -> any DDSReaderHandle

    /// The readers `writer` is matched with at this moment. A service client reads from
    /// them which RMW its server runs on. The default lists none.
    func matchedSubscriptions(writer: any DDSWriterHandle) -> [DDSDiscoveredEndpoint]

    /// `writeRawCDR` for a writer whose samples are answered by their identity: calls
    /// `willWrite` with the sequence number the sample is about to get, before the
    /// sample can reach a reader, so the caller can file the number first and a reply
    /// never finds it missing. `willWrite` runs under the writer's lock and must not
    /// call the client. Every sample of such a writer goes through this method.
    ///
    /// - Throws: ``DDSError/writeFailed(_:)``, also when the writer's sequence numbers
    ///   are not known: after a failed write of this writer, or in the default, which
    ///   knows none.
    func writeRawCDR(
        writer: any DDSWriterHandle,
        data: Data,
        timestamp: UInt64,
        willWrite: (Int64) -> Void
    ) throws
}

extension DDSClientProtocol {
    /// Default: optimistically report the publication as matched. Concrete
    /// conformers (e.g. CycloneDDS-backed bridges) should override this with
    /// `dds_get_publication_matched_status`.
    package func isPublicationMatched(writer: any DDSWriterHandle) -> Bool { true }

    /// Default: optimistically report the subscription as matched. Concrete
    /// conformers (e.g. CycloneDDS-backed bridges) should override this with
    /// `dds_get_subscription_matched_status`.
    package func isSubscriptionMatched(reader: any DDSReaderHandle) -> Bool { true }

    /// Default: unknown. CycloneDDS-backed conformers report the real count.
    package func publicationMatchedCount(writer: any DDSWriterHandle) -> Int? { nil }

    /// Default: no sample has a related sample identity.
    package func createRawReader(
        topicName: String,
        typeName: String,
        qos: DDSBridgeQoSConfig,
        userData: String?,
        identityHandler: @escaping @Sendable (Data, UInt64, DDSSampleIdentity?) -> Void
    ) throws -> any DDSReaderHandle {
        try createRawReader(topicName: topicName, typeName: typeName, qos: qos, userData: userData) {
            identityHandler($0, $1, nil)
        }
    }

    /// Default: no matched reader is known.
    package func matchedSubscriptions(writer: any DDSWriterHandle) -> [DDSDiscoveredEndpoint] { [] }

    /// Default: the sequence numbers of a writer are not known.
    package func writeRawCDR(
        writer: any DDSWriterHandle,
        data: Data,
        timestamp: UInt64,
        willWrite: (Int64) -> Void
    ) throws {
        throw DDSError.writeFailed("this DDS client does not know its writers' sequence numbers")
    }

    /// Default: unknown, so the session does not announce its nodes.
    package func participantGUID() -> [UInt8]? { nil }

    /// Default: unknown, so the writer is left out of `ros_discovery_info`.
    package func writerGUID(_ writer: any DDSWriterHandle) -> [UInt8]? { nil }

    /// Default: unknown, so the reader is left out of `ros_discovery_info`.
    package func readerGUID(_ reader: any DDSReaderHandle) -> [UInt8]? { nil }

    /// Default: nothing discovered, so the graph is empty.
    package func discoverySnapshot() throws -> DDSDiscoverySnapshot { DDSDiscoverySnapshot() }
}
