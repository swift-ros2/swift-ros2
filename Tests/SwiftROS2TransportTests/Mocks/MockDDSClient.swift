import Foundation
import SwiftROS2Transport

/// In-memory DDSClientProtocol used by DDSTransportSession unit tests.
final class MockDDSClient: DDSClientProtocol, @unchecked Sendable {
    private let lock = NSLock()

    // Configurable behavior
    var isAvailable = true
    var sessionConnected = false
    var sessionIdValue: String? = "mock-dds-session"
    /// Reported by `participantGUID()`. `nil` (the default) leaves the session
    /// without a `ros_discovery_info` writer.
    var participantGuidValue: [UInt8]?
    /// Throws from `createRawReader` once this many more readers have been created.
    var failReaderAfter: Int?

    // Recorded invocations
    private(set) var sessionCreations: [(domainId: Int32, config: DDSBridgeDiscoveryConfig)] = []
    private(set) var sessionDestructions = 0
    private(set) var writers: [(topic: String, type: String, qos: DDSBridgeQoSConfig, userData: String?)] = []
    private(set) var writes: [(topic: String, data: Data, timestamp: UInt64)] = []
    private(set) var destroyedWriters = 0
    private(set) var readers:
        [(topic: String, type: String, qos: DDSBridgeQoSConfig, userData: String?, handler: (Data, UInt64) -> Void)] =
            []
    private(set) var destroyedReaders = 0

    // Publication-match override (per topic). Used to drive `waitForService`.
    private var matchedTopics: Set<String> = []

    // Endpoint GUIDs: a fixed 12-byte prefix plus a big-endian counter.
    private var nextEntityId: UInt32 = 0

    /// The next endpoint GUID. Caller holds `lock`.
    private func makeGuidLocked() -> [UInt8] {
        nextEntityId += 1
        return entityGuidPrefix + withUnsafeBytes(of: nextEntityId.bigEndian, Array.init)
    }

    /// The default 12-byte prefix of every endpoint GUID the mock hands out.
    static let guidPrefix: [UInt8] = Array(repeating: 0xAB, count: 12)

    /// The 12-byte prefix of the endpoint GUIDs this mock hands out. Topic graph tests
    /// give each mock its own, because the in-process node registry is shared by every
    /// session in the test process.
    var entityGuidPrefix: [UInt8] = MockDDSClient.guidPrefix

    // MARK: Discovery snapshot

    /// What `discoverySnapshot()` returns.
    var discoverySnapshotValue = DDSDiscoverySnapshot()
    /// Thrown by `discoverySnapshot()` when set.
    var discoverySnapshotError: (any Error)?
    /// Runs inside every `discoverySnapshot()` call, before it returns.
    var onDiscoverySnapshot: (@Sendable () -> Void)?
    private(set) var discoverySnapshotCalls = 0

    func discoverySnapshot() throws -> DDSDiscoverySnapshot {
        lock.lock()
        discoverySnapshotCalls += 1
        let value = discoverySnapshotValue
        let error = discoverySnapshotError
        let hook = onDiscoverySnapshot
        lock.unlock()
        hook?()
        if let error { throw error }
        return value
    }

    // Pending `awaitWrite` callers waiting for the next write to a topic.
    // Resumed eagerly from `writeRawCDR` so the test does not have to wait
    // for the next 5 ms poll tick.
    private var writeWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    /// Test hook: closure invoked on every `writeRawCDR` to a request-style
    /// topic (suffix matching is the caller's job). If it returns non-nil
    /// bytes, the mock synchronously delivers those bytes to readers on the
    /// matching reply topic — a quick way to wire up service / action
    /// request-reply round-trips without a real DDS bus.
    var serviceReplyHandler: (@Sendable (_ requestTopic: String, _ requestData: Data) -> Data?)?

    /// Test helper: per-topic capture of every `writeRawCDR` payload.
    var writesByTopic: [String: [Data]] {
        lock.lock()
        defer { lock.unlock() }
        var out: [String: [Data]] = [:]
        for w in writes {
            out[w.topic, default: []].append(w.data)
        }
        return out
    }

    func createSession(domainId: Int32, discoveryConfig: DDSBridgeDiscoveryConfig) throws {
        lock.lock()
        defer { lock.unlock() }
        sessionCreations.append((domainId, discoveryConfig))
        sessionConnected = true
    }

    func destroySession() throws {
        lock.lock()
        defer { lock.unlock() }
        sessionDestructions += 1
        sessionConnected = false
    }

    func isConnected() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return sessionConnected
    }

    func getSessionId() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return sessionIdValue
    }

    func createRawWriter(
        topicName: String, typeName: String,
        qos: DDSBridgeQoSConfig, userData: String?
    ) throws -> any DDSWriterHandle {
        lock.lock()
        defer { lock.unlock() }
        let handle = MockDDSWriterHandle(topic: topicName, guid: makeGuidLocked())
        writers.append((topicName, typeName, qos, userData))
        writerHandles.append(handle)
        return handle
    }

    func writeRawCDR(writer: any DDSWriterHandle, data: Data, timestamp: UInt64) throws {
        let waitersToWake: [CheckedContinuation<Void, Never>]
        let topic: String
        let replyHandler: (@Sendable (String, Data) -> Data?)?
        do {
            lock.lock()
            defer { lock.unlock() }
            topic = (writer as? MockDDSWriterHandle)?.topic ?? "<unknown>"
            writes.append((topic, data, timestamp))
            waitersToWake = writeWaiters.removeValue(forKey: topic) ?? []
            replyHandler = serviceReplyHandler
        }
        for waiter in waitersToWake { waiter.resume() }

        // If a reply handler is registered and the write landed on a request
        // topic, invoke it and route any returned reply bytes to the matching
        // reply topic's readers. The reply-topic mapping mirrors what
        // `DDSWireCodec` produces: `rq/<path>Request` → `rr/<path>Reply`.
        if let replyHandler, let replyBytes = replyHandler(topic, data),
            let replyTopic = Self.replyTopic(forRequestTopic: topic)
        {
            deliver(toTopic: replyTopic, data: replyBytes, timestamp: 0)
        }
    }

    /// Map a `rq/<path>Request` topic to its paired `rr/<path>Reply` topic.
    /// Used by the in-process service-reply test hook. Returns `nil` if the
    /// input does not match the expected request-topic shape.
    private static func replyTopic(forRequestTopic topic: String) -> String? {
        guard topic.hasPrefix("rq/"), topic.hasSuffix("Request") else { return nil }
        let body = topic.dropFirst("rq/".count).dropLast("Request".count)
        return "rr/\(body)Reply"
    }

    func destroyWriter(_ writer: any DDSWriterHandle) {
        lock.lock()
        defer { lock.unlock() }
        destroyedWriters += 1
        (writer as? MockDDSWriterHandle)?.markClosed()
    }

    func createRawReader(
        topicName: String, typeName: String,
        qos: DDSBridgeQoSConfig, userData: String?,
        handler: @escaping @Sendable (Data, UInt64) -> Void
    ) throws -> any DDSReaderHandle {
        lock.lock()
        defer { lock.unlock() }
        if let remaining = failReaderAfter {
            guard remaining > 0 else { throw DDSError.readerCreationFailed("mock") }
            failReaderAfter = remaining - 1
        }
        readers.append((topicName, typeName, qos, userData, handler))
        let handle = MockDDSReaderHandle(topic: topicName, guid: makeGuidLocked())
        readerHandles.append(handle)
        return handle
    }

    func destroyReader(_ reader: any DDSReaderHandle) {
        lock.lock()
        defer { lock.unlock() }
        destroyedReaders += 1
        (reader as? MockDDSReaderHandle)?.markClosed()
    }

    // Service request mapping: the readers a writer is matched with, the sequence
    // numbers of its samples, and readers that also get a related sample identity.
    private var matchedReaders: [String: [DDSDiscoveredEndpoint]] = [:]
    private var lastSequenceNumbers: [String: Int64] = [:]
    private var identityHandlers: [(topic: String, handler: (Data, UInt64, DDSSampleInfo) -> Void)] = []
    private var requestReaderTopics: [String] = []
    private var writesRelatedIdentityValue = false
    private var relatedWrites: [(topic: String, related: DDSSampleIdentity?, queries: Int)] = []
    private var subscriptionQueries: [String: Int] = [:]
    private var hiddenQueries: [String: Int] = [:]

    /// The topics of the readers created with `takesRequests`.
    func topicsOfRequestReaders() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return requestReaderTopics
    }

    /// Makes `matchedSubscriptions(writer:)` list no reader the next `queries` times it is
    /// asked for a writer on `topic`: a reader that the writer has not matched yet.
    func hideMatchedReaders(topic: String, forQueries queries: Int) {
        lock.lock()
        defer { lock.unlock() }
        hiddenQueries[topic] = queries
    }

    /// How often `matchedSubscriptions(writer:)` had been asked for a writer on `topic`
    /// when each sample was written to it through the sample-identity write, oldest first.
    func subscriptionQueriesBeforeRelatedWrites(topic: String) -> [Int] {
        lock.lock()
        defer { lock.unlock() }
        return relatedWrites.filter { $0.topic == topic }.map(\.queries)
    }

    /// Whether the mock stands for a CycloneDDS that can send a related sample identity.
    func setWritesRelatedIdentity(_ value: Bool) {
        lock.lock()
        defer { lock.unlock() }
        writesRelatedIdentityValue = value
    }

    var writesRelatedIdentity: Bool {
        lock.lock()
        defer { lock.unlock() }
        return writesRelatedIdentityValue
    }

    /// The related sample identity of each sample written to `topic` through the
    /// sample-identity write, oldest first.
    func relatedIdentities(topic: String) -> [DDSSampleIdentity?] {
        lock.lock()
        defer { lock.unlock() }
        return relatedWrites.filter { $0.topic == topic }.map(\.related)
    }

    /// Sets what `matchedSubscriptions(writer:)` returns for writers on `topic`: readers
    /// with these GUIDs and USER_DATA.
    func setMatchedReaders(topic: String, _ readers: [(guid: [UInt8], userData: String)]) {
        lock.lock()
        defer { lock.unlock() }
        matchedReaders[topic] = readers.map {
            DDSDiscoveredEndpoint(
                endpointGUID: $0.guid, participantGUID: Array($0.guid.prefix(12)) + [0, 0, 1, 0xC1],
                topicName: topic, typeName: "", reliability: .reliable, durability: .volatile,
                userData: Array($0.userData.utf8))
        }
    }

    func matchedSubscriptions(writer: any DDSWriterHandle) -> [DDSDiscoveredEndpoint] {
        lock.lock()
        defer { lock.unlock() }
        guard let mock = writer as? MockDDSWriterHandle else { return [] }
        subscriptionQueries[mock.topic, default: 0] += 1
        if let hidden = hiddenQueries[mock.topic], hidden > 0 {
            hiddenQueries[mock.topic] = hidden - 1
            return []
        }
        return matchedReaders[mock.topic] ?? []
    }

    /// Counts the samples of each topic's writer from 1, as CycloneDDS numbers them, and
    /// keeps each sample's related sample identity.
    func writeRawCDR(
        writer: any DDSWriterHandle, data: Data, timestamp: UInt64, related: DDSSampleIdentity?,
        willWrite: ((Int64) -> Void)?
    ) throws {
        let topic = (writer as? MockDDSWriterHandle)?.topic ?? "<unknown>"
        let (sequenceNumber, canRelate): (Int64, Bool) = {
            lock.lock()
            defer { lock.unlock() }
            guard related == nil || writesRelatedIdentityValue else { return (0, false) }
            lastSequenceNumbers[topic, default: 0] += 1
            relatedWrites.append((topic, related, subscriptionQueries[topic, default: 0]))
            return (lastSequenceNumbers[topic, default: 0], true)
        }()
        guard canRelate else {
            throw DDSError.writeFailed("the mock was not told it can send a related sample identity")
        }
        willWrite?(sequenceNumber)
        try writeRawCDR(writer: writer, data: data, timestamp: timestamp)
    }

    func createRawReader(
        topicName: String, typeName: String,
        qos: DDSBridgeQoSConfig, userData: String?, takesRequests: Bool,
        identityHandler: @escaping @Sendable (Data, UInt64, DDSSampleInfo) -> Void
    ) throws -> any DDSReaderHandle {
        // Also a plain reader, so `deliver(toTopic:)` reaches it with nothing beside
        // the data.
        let reader = try createRawReader(topicName: topicName, typeName: typeName, qos: qos, userData: userData) {
            identityHandler($0, $1, DDSSampleInfo())
        }
        lock.lock()
        defer { lock.unlock() }
        if takesRequests { requestReaderTopics.append(topicName) }
        identityHandlers.append((topicName, identityHandler))
        return reader
    }

    /// Test helper: deliver a sample with a related sample identity, as a reply of
    /// rmw_fastrtps_cpp has it, to the readers on `topic` that take one.
    func deliver(toTopic topic: String, data: Data, relatedIdentity: DDSSampleIdentity) {
        deliver(toTopic: topic, data: data, info: DDSSampleInfo(related: relatedIdentity))
    }

    /// Test helper: deliver a sample with what it carries beside its data, as a sample
    /// of rmw_fastrtps_cpp has it, to the readers on `topic` that take that.
    func deliver(toTopic topic: String, data: Data, info: DDSSampleInfo) {
        let handlers: [(Data, UInt64, DDSSampleInfo) -> Void] = {
            lock.lock()
            defer { lock.unlock() }
            return identityHandlers.filter { $0.topic == topic }.map { $0.handler }
        }()
        for handler in handlers {
            handler(data, 0, info)
        }
    }

    /// Test helper: deliver a sample to readers on the given topic.
    func deliver(toTopic topic: String, data: Data, timestamp: UInt64) {
        let handlers: [(Data, UInt64) -> Void] = {
            lock.lock()
            defer { lock.unlock() }
            return readers.filter { $0.topic == topic }.map { $0.handler }
        }()
        for handler in handlers {
            handler(data, timestamp)
        }
    }

    /// Plan-spec alias for `deliver(toTopic:data:timestamp:)`. Async to mirror
    /// real-network callers; the underlying delivery is synchronous.
    func deliverToReader(topic: String, wire: Data, timestamp: UInt64) async throws {
        deliver(toTopic: topic, data: wire, timestamp: timestamp)
    }

    /// Test helper used by action / service tests: deliver a request-style
    /// sample (the bytes have already been wrapped by `SampleIdentityPrefix`)
    /// to readers on the given request topic. Synonym for `deliver` — exists
    /// to match the action-transport plan vocabulary.
    func deliverRequestSample(topic: String, data: Data) {
        deliver(toTopic: topic, data: data, timestamp: 0)
    }

    /// Test helper used by action tests: deliver a subscriber-style sample
    /// (e.g. a `_action/feedback` or `_action/status` frame) to readers on
    /// the given topic.
    func deliverSubscriberSample(topic: String, data: Data) {
        deliver(toTopic: topic, data: data, timestamp: 0)
    }

    /// Wait up to `timeout` for a `writeRawCDR` on `topic`. If one has
    /// already landed by the time this is called, it is returned immediately;
    /// otherwise the call suspends until the next write arrives or the
    /// timeout elapses. `writeRawCDR` resumes any pending waiter eagerly, so
    /// there is no poll latency. Returns `nil` only if the timeout elapsed
    /// without any write to `topic`.
    ///
    /// Tests call this at most once per topic, so "latest write or wait for
    /// first" semantics match the intent. A baseline-vs-count scheme races
    /// with eagerly-scheduled writer tasks (the writer can land on another
    /// thread before the baseline is captured, leaving the waiter blocked
    /// forever) — see PR fixing the x86_64 jazzy CI flake.
    func awaitWrite(topic: String, timeout: Duration) async throws -> Data? {
        // Returns true iff the write-watcher arm won the race; only then is
        // the recorded write within the timeout boundary and safe to return.
        // If the sleep arm wins first, return nil even if a late write lands
        // before `lastWritten` runs — otherwise tests would silently pass on
        // post-deadline writes and the timeout assertion becomes a lie.
        let writeWon = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await self.waitUntilWriteExists(topic: topic)
                return true
            }
            group.addTask {
                // Cancellation = the write came first. Swallow & exit.
                do {
                    try await Task.sleep(for: timeout)
                } catch {}
                return false
            }
            let winner = await group.next() ?? false
            group.cancelAll()
            self.flushWriteWaiters(topic: topic)
            await group.waitForAll()
            return winner
        }
        return writeWon ? lastWritten(topic: topic) : nil
    }

    /// Suspend until at least one write to `topic` has been recorded. The
    /// check + registration happen under `lock`, so a write that lands
    /// concurrently with the call cannot slip past us.
    private func waitUntilWriteExists(topic: String) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if writes.contains(where: { $0.topic == topic }) {
                lock.unlock()
                cont.resume()
                return
            }
            writeWaiters[topic, default: []].append(cont)
            lock.unlock()
        }
    }

    /// Resume any waiters registered for `topic` without recording a write —
    /// used to drain stale continuations after a timeout cancels the wait.
    private func flushWriteWaiters(topic: String) {
        let drained: [CheckedContinuation<Void, Never>]
        do {
            lock.lock()
            defer { lock.unlock() }
            drained = writeWaiters.removeValue(forKey: topic) ?? []
        }
        for waiter in drained { waiter.resume() }
    }

    /// Last write recorded on `topic`, or `nil` if no writes happened.
    func lastWritten(topic: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return writes.last(where: { $0.topic == topic })?.data
    }

    /// Mark the given DDS topic as having matched subscribers. Affects what
    /// `isPublicationMatched(writer:)` returns for any writer on that topic.
    func markPublicationsMatched(topic: String) {
        lock.lock()
        defer { lock.unlock() }
        matchedTopics.insert(topic)
    }

    func isPublicationMatched(writer: any DDSWriterHandle) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let mock = writer as? MockDDSWriterHandle else { return false }
        return matchedTopics.contains(mock.topic)
    }

    // Subscription-match override (per topic). Used to drive `waitForService`.
    private var matchedReaderTopics: Set<String> = []

    /// Mark the given DDS topic as having matched publications. Affects what
    /// `isSubscriptionMatched(reader:)` returns for any reader on that topic.
    func markSubscriptionsMatched(topic: String) {
        lock.lock()
        defer { lock.unlock() }
        matchedReaderTopics.insert(topic)
    }

    func isSubscriptionMatched(reader: any DDSReaderHandle) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let mock = reader as? MockDDSReaderHandle else { return false }
        return matchedReaderTopics.contains(mock.topic)
    }

    private var matchedCounts: [String: Int] = [:]

    /// Sets what `publicationMatchedCount(writer:)` returns for writers on `topic`;
    /// `nil` means unknown.
    func setMatchedCount(topic: String, _ count: Int?) {
        lock.lock()
        defer { lock.unlock() }
        matchedCounts[topic] = count
    }

    func publicationMatchedCount(writer: any DDSWriterHandle) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard let mock = writer as? MockDDSWriterHandle else { return nil }
        return matchedCounts[mock.topic]
    }

    func participantGUID() -> [UInt8]? {
        lock.lock()
        defer { lock.unlock() }
        return participantGuidValue
    }

    func writerGUID(_ writer: any DDSWriterHandle) -> [UInt8]? {
        (writer as? MockDDSWriterHandle)?.guid
    }

    func readerGUID(_ reader: any DDSReaderHandle) -> [UInt8]? {
        (reader as? MockDDSReaderHandle)?.guid
    }

    /// Every sample written to `topic`, oldest first.
    func allWrites(topic: String) -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        return writes.filter { $0.topic == topic }.map(\.data)
    }

    /// The writers created on `topic` that are not closed yet.
    func openWriterCount(topic: String) -> Int {
        createdWriterHandles.filter { $0.topic == topic && $0.isActive }.count
    }

    /// Every writer handle created, oldest first.
    var createdWriterHandles: [MockDDSWriterHandle] {
        lock.lock()
        defer { lock.unlock() }
        return writerHandles
    }

    /// Every reader handle created, oldest first.
    var createdReaderHandles: [MockDDSReaderHandle] {
        lock.lock()
        defer { lock.unlock() }
        return readerHandles
    }

    private var writerHandles: [MockDDSWriterHandle] = []
    private var readerHandles: [MockDDSReaderHandle] = []
}

final class MockDDSWriterHandle: DDSWriterHandle, @unchecked Sendable {
    let topic: String
    let guid: [UInt8]
    private var closed = false
    private let lock = NSLock()

    init(topic: String, guid: [UInt8] = []) {
        self.topic = topic
        self.guid = guid
    }

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !closed
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        closed = true
    }

    func markClosed() { close() }
}

final class MockDDSReaderHandle: DDSReaderHandle, @unchecked Sendable {
    let topic: String
    let guid: [UInt8]
    private var closed = false
    private let lock = NSLock()

    init(topic: String, guid: [UInt8] = []) {
        self.topic = topic
        self.guid = guid
    }

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !closed
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        closed = true
    }

    func markClosed() { close() }
}
