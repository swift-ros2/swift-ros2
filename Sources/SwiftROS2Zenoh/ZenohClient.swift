//
// ZenohClient.swift
// Swift wrapper for zenoh-pico C-FFI bridge, the default ZenohClientProtocol implementation
//
// Provides a Swift-friendly API for Zenoh operations with proper error handling,
// resource management, and type safety. Conforms to ZenohClientProtocol so that
// SwiftROS2Transport can drive the session without a C dependency.
//

import CZenohBridge
import Foundation
import SwiftROS2Transport

#if canImport(os.log)
    import os.log
#else
    /// Minimal shim so the os.log call sites compile on Linux. Logs are
    /// discarded — debug output on Linux is currently the C-layer fprintf.
    package struct Logger {
        package init(subsystem: String, category: String) {}
        package func info(_ message: @autoclosure () -> String) {}
        package func error(_ message: @autoclosure () -> String) {}
        package func debug(_ message: @autoclosure () -> String) {}
        package func warning(_ message: @autoclosure () -> String) {}
    }
#endif

// MARK: - Declared Publisher

/// A declared zenoh-pico publisher. Unlike a bare key expression it reports
/// whether any subscriber matches it.
final class ZenohDeclaredPublisher: ZenohPublisherHandle, @unchecked Sendable {
    fileprivate let membership = EntityMembership()
    private var handle: OpaquePointer?
    private weak var session: ZenohClient?
    private let lock = NSLock()

    fileprivate init(handle: OpaquePointer, session: ZenohClient) {
        self.handle = handle
        self.session = session
    }

    func put(payload: Data, attachment: Data?) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let h = handle else {
            throw ZenohError.putFailed("Publisher closed")
        }
        guard let client = session, let sess = client.sessionHandle else {
            throw ZenohError.putFailed("Session not open")
        }
        let result = payload.withUnsafeBytes { payloadPtr -> Int8 in
            let payloadBase = payloadPtr.baseAddress?.assumingMemoryBound(to: UInt8.self)
            guard let attachment else {
                return zenoh_publisher_put(sess, h, payloadBase, payload.count, nil, 0)
            }
            return attachment.withUnsafeBytes { attachmentPtr in
                zenoh_publisher_put(
                    sess, h, payloadBase, payload.count,
                    attachmentPtr.baseAddress?.assumingMemoryBound(to: UInt8.self), attachment.count)
            }
        }
        if result == -2 {
            // ZENOH_ERROR_SESSION_CLOSED: router connection lost
            client.markSessionLost()
            throw ZenohError.sessionDisconnected("Router connection lost")
        } else if result == ZENOH_ERROR_TRANSPORT_LOST {
            // The session lost its router but is still open: keep it so that
            // close() can release it.
            throw ZenohError.sessionDisconnected("Router connection lost")
        } else if result < 0 {
            throw ZenohError.putFailed("Error code: \(result)")
        }
    }

    /// Takes only this publisher's lock. The bridge reaches the session through
    /// the publisher's own session reference and takes no lock, so there is no
    /// lock-order inversion with paths that hold the client and then a
    /// publisher lock (close, undeclare). A session that has lost its router
    /// reports `nil` (ZENOH_ERROR_TRANSPORT_LOST).
    func matchingStatus() -> Bool? {
        lock.lock()
        defer { lock.unlock() }
        guard let h = handle else { return nil }
        var matching = false
        return zenoh_publisher_matching_status(h, &matching) == 0 ? matching : nil
    }

    func close() throws {
        // Take the handle out under the lock and undeclare outside it. `put`
        // and `matchingStatus` hold the lock for their whole call, so once the
        // handle is gone nothing uses it. With zenoh-pico 1.10 undeclaring a
        // publisher with a heartbeat waits until the session's thread has
        // finished what it is running; if that is a subscription handler about
        // to publish here, it must find the publisher closed instead of waiting
        // for this lock, or the two would wait for each other.
        lock.lock()
        var h = handle
        handle = nil
        lock.unlock()
        guard h != nil else { return }
        defer { membership.end() }
        let result = zenoh_undeclare_publisher(&h)
        if result < 0 {
            throw ZenohError.internalError("Publisher undeclare failed: \(result)")
        }
    }

    deinit {
        try? close()
    }
}

// MARK: - Subscriber

/// Represents an active subscription
class ZenohSubscriber {
    fileprivate let membership = EntityMembership()
    private var handle: OpaquePointer?
    private weak var session: ZenohClient?
    private var handler: (ZenohSample) -> Void
    private var contextBox: Unmanaged<SubscriberContext>?
    private let lock = NSLock()

    fileprivate init(
        handle: OpaquePointer,
        session: ZenohClient,
        handler: @escaping (ZenohSample) -> Void,
        contextBox: Unmanaged<SubscriberContext>
    ) {
        self.handle = handle
        self.session = session
        self.handler = handler
        self.contextBox = contextBox
    }

    /// Closes the subscription
    func close() throws {
        // Take the handle out under the lock: only one caller undeclares. With
        // zenoh-pico 1.10 an undeclare from another thread waits for the
        // handler call in progress, and that handler may close this
        // subscription too. It must find it closed, not undeclare the same
        // handle a second time.
        lock.lock()
        let taken = handle
        handle = nil
        lock.unlock()
        guard let h = taken else {
            throw ZenohError.internalError("Subscriber already closed")
        }
        defer { membership.end() }

        // Release Swift-side resources regardless of the C-side outcome so a
        // failed undeclare does not leak the retained context.
        defer {
            contextBox?.release()
            contextBox = nil
        }

        guard let sess = session, let sessionHandle = sess.sessionHandle else {
            throw ZenohError.internalError("Session is no longer valid")
        }

        var mutableHandle: OpaquePointer? = h
        let result = zenoh_undeclare_subscriber(sessionHandle, &mutableHandle)

        if result < 0 {
            throw ZenohError.unsubscribeFailed("Error code: \(result)")
        }
    }

    deinit {
        // Try to close on deallocation
        try? close()
    }
}

// MARK: - Liveliness Token

/// Represents an active liveliness token for ROS 2 discovery
class LivelinessToken {
    fileprivate let membership = EntityMembership()
    private var handle: OpaquePointer?
    private weak var session: ZenohClient?

    fileprivate init(handle: OpaquePointer, session: ZenohClient) {
        self.handle = handle
        self.session = session
    }

    /// Closes the liveliness token
    func close() throws {
        guard let h = handle else {
            throw ZenohError.internalError("Liveliness token already closed")
        }

        guard let sess = session, let sessionHandle = sess.sessionHandle else {
            throw ZenohError.internalError("Session is no longer valid")
        }

        var mutableHandle: OpaquePointer? = h
        let result = zenoh_undeclare_liveliness_token(sessionHandle, &mutableHandle)

        if result < 0 {
            throw ZenohError.internalError("Failed to undeclare liveliness token: error code \(result)")
        }

        handle = nil
        membership.end()
    }

    deinit {
        // Try to close on deallocation
        try? close()
    }
}

// MARK: - Zenoh Client

/// Default `ZenohClientProtocol` implementation backed by zenoh-pico via `CZenohBridge`.
/// Runs on every platform the package supports (iOS, iPadOS, macOS, Mac Catalyst,
/// visionOS, and Linux — the Linux build swaps in a no-op `Logger` shim for `os.log`).
/// Manages a Zenoh session and provides methods for publishing and subscribing.
///
/// Thread-safety: `ZenohClient` is NOT safe for concurrent calls to `open` / `close` /
/// `put` / `subscribe` across multiple threads. Callers must serialize these calls themselves
/// (e.g., via `ZenohTransportSession` or an actor). The internal `resourceLock` only protects
/// the tracked-resource arrays, not the `session` pointer itself.
package class ZenohClient: ZenohClientProtocol {
    private let log = Logger(subsystem: "com.youtalk.swift-ros2", category: "Zenoh")

    private var session: OpaquePointer?
    private var declaredPublishers: [ZenohDeclaredPublisher] = []
    private var subscribers: [ZenohSubscriber] = []
    private var livelinessTokens: [LivelinessToken] = []
    private var queryables: [ZenohQueryable] = []
    private let resourceLock = NSLock()

    // Internal access for nested types
    fileprivate var sessionHandle: OpaquePointer? {
        return session
    }

    /// Takes a resource that has closed off its list.
    private func remove<Resource: AnyObject>(
        _ resource: Resource, from list: ReferenceWritableKeyPath<ZenohClient, [Resource]>
    ) {
        resourceLock.lock()
        self[keyPath: list].removeAll { $0 === resource }
        resourceLock.unlock()
    }

    /// Initializes the client; call `open` / `createSession` to connect.
    package init() {
        // Empty init - call open() to connect
    }

    // MARK: - Session Management

    /// Opens a Zenoh session
    /// - Parameter locator: Connection string (e.g., "tcp/127.0.0.1:7447")
    /// - Throws: ZenohError if the session cannot be opened
    package func open(locator: String) throws {
        guard session == nil else {
            throw ZenohError.sessionCreationFailed("Session already open")
        }

        log.debug("Opening session with locator: \(locator)")

        var sessionPtr: OpaquePointer?
        let result = locator.withCString { locatorPtr in
            return zenoh_open_session(locatorPtr, &sessionPtr)
        }

        if result < 0 || sessionPtr == nil {
            log.error("Session creation failed with code \(result)")
            throw ZenohError.sessionCreationFailed(
                "Connection failed (error code: \(result)). Please verify:\n"
                    + "• Router address and port\n"
                    + "• Network connectivity\n"
                    + "• Local Network permission is enabled in Settings"
            )
        }

        log.info("Session opened successfully")
        session = sessionPtr
    }

    /// Closes the Zenoh session and cleans up all resources
    /// - Throws: ZenohError if the session cannot be closed
    package func close() throws {
        guard let sess = session else {
            throw ZenohError.sessionCloseFailed("Session not open")
        }

        // Copy resources under lock, then close them outside the lock so that
        // ZenohSubscriber / LivelinessToken teardown — which calls back into
        // zenoh_undeclare_* — does not run while we hold resourceLock.
        let tokensToClose: [LivelinessToken]
        let subscribersToClose: [ZenohSubscriber]
        let queryablesToClose: [ZenohQueryable]
        let publishersToClose: [ZenohDeclaredPublisher]
        resourceLock.lock()
        publishersToClose = declaredPublishers
        tokensToClose = livelinessTokens
        subscribersToClose = subscribers
        queryablesToClose = queryables
        livelinessTokens.removeAll()
        subscribers.removeAll()
        queryables.removeAll()
        declaredPublishers.removeAll()
        resourceLock.unlock()

        // Undeclare publishers before the tokens and the session
        for publisher in publishersToClose {
            try? publisher.close()
        }

        // Clean up liveliness tokens
        for token in tokensToClose {
            try? token.close()
        }

        // Clean up subscribers
        for subscriber in subscribersToClose {
            try? subscriber.close()
        }

        // Clean up queryables
        for queryable in queryablesToClose {
            try? queryable.close()
        }

        // Close the session
        var mutableSess: OpaquePointer? = sess
        let result = zenoh_close_session(&mutableSess)

        if result < 0 {
            throw ZenohError.sessionCloseFailed("Error code: \(result)")
        }

        session = nil
    }

    /// Gets the Zenoh session ID as a hex string
    /// - Returns: The session ID (32 hex characters)
    /// - Throws: ZenohError if the session is not open or if getting the ID fails
    package func getSessionId() throws -> String {
        guard let sess = session else {
            throw ZenohError.internalError("Session not open")
        }

        var buffer = [CChar](repeating: 0, count: 33)  // 32 hex chars + null terminator
        let result = zenoh_get_session_id(sess, &buffer, 33)

        if result < 0 {
            throw ZenohError.internalError("Failed to get session ID: error code \(result)")
        }

        return String(cString: buffer)
    }

    /// Checks if the Zenoh session is healthy and can safely publish.
    /// This performs a lightweight health check to detect stale sessions
    /// after sleep/wake cycles and sessions that have lost their router.
    /// - Returns: true if session is healthy, false if stale, not connected,
    ///   or its router is gone
    package func isSessionHealthy() -> Bool {
        guard let sess = session else {
            return false
        }
        return zenoh_is_session_healthy(sess)
    }

    // MARK: - Publishers

    /// Drops the session after zenoh-pico reported it closed (router lost).
    fileprivate func markSessionLost() {
        session = nil
    }

    /// Declares a publisher on a key expression
    ///
    /// `options.cacheDepth > 0` declares an advanced publisher (rmw_zenoh's
    /// TRANSIENT_LOCAL) that caches that many samples for late joiners. When this
    /// build has no advanced publication it falls back to a plain publisher, so
    /// the topic still works and late joiners wait for the next sample.
    package func declarePublisher(
        _ keyExpr: String,
        options: ZenohPublisherOptions
    ) throws -> any ZenohPublisherHandle {
        guard let sess = session else {
            throw ZenohError.keyExprDeclarationFailed("Session not open")
        }
        var publisherPtr: OpaquePointer?
        let result = keyExpr.withCString { keyExprCStr -> Int8 in
            if options.cacheDepth > 0 {
                return zenoh_declare_advanced_publisher(
                    sess, keyExprCStr, options.cacheDepth, options.heartbeatMs, options.blockOnCongestion,
                    &publisherPtr)
            }
            return zenoh_declare_publisher(sess, keyExprCStr, options.blockOnCongestion, &publisherPtr)
        }
        if result == -3, options.cacheDepth > 0 {
            // ZENOH_MATCHING_UNKNOWN: no advanced publication in this build
            return try declarePublisher(
                keyExpr, options: ZenohPublisherOptions(blockOnCongestion: options.blockOnCongestion))
        }
        guard result >= 0, let handle = publisherPtr else {
            throw ZenohError.keyExprDeclarationFailed("Publisher declaration failed, error code: \(result)")
        }
        let publisher = ZenohDeclaredPublisher(handle: handle, session: self)
        resourceLock.lock()
        declaredPublishers.append(publisher)
        resourceLock.unlock()
        publisher.membership.join { [weak self, weak publisher] in
            if let publisher { self?.remove(publisher, from: \.declaredPublishers) }
        }
        return publisher
    }

    // MARK: - Subscription

    /// Subscribes to a key expression with a callback handler
    /// - Parameters:
    ///   - keyExpr: The key expression to subscribe to
    ///   - handler: Callback to invoke when samples are received
    /// - Returns: A handle conforming to ZenohSubscriberHandle
    /// - Throws: ZenohError if subscription fails
    package func subscribe(
        keyExpr: String,
        handler: @escaping (ZenohSample) -> Void
    ) throws -> any ZenohSubscriberHandle {
        guard let sess = session else {
            throw ZenohError.subscribeFailed("Session not open")
        }

        // Create a boxed handler that Swift can pass to C
        let contextBox = Unmanaged.passRetained(SubscriberContext(handler: handler))
        let context = UnsafeMutableRawPointer(contextBox.toOpaque())

        var subscriberPtr: OpaquePointer?
        let result = keyExpr.withCString { keyExprCStr in
            zenoh_declare_subscriber(sess, keyExprCStr, subscriberCallbackBridge, context, &subscriberPtr)
        }

        guard result >= 0, let subHandle = subscriberPtr else {
            contextBox.release()
            throw ZenohError.subscribeFailed("Error code: \(result)")
        }

        let subscriber = ZenohSubscriber(
            handle: subHandle,
            session: self,
            handler: handler,
            contextBox: contextBox
        )
        resourceLock.lock()
        subscribers.append(subscriber)
        resourceLock.unlock()
        subscriber.membership.join { [weak self, weak subscriber] in
            if let subscriber { self?.remove(subscriber, from: \.subscribers) }
        }
        return subscriber
    }

    // MARK: - Liveliness Tokens

    /// Declares a liveliness token for ROS 2 entity discovery
    /// - Parameter keyExpr: The liveliness token key expression (e.g., "@ros2_lv/0/...")
    /// - Returns: A handle conforming to ZenohLivelinessTokenHandle
    /// - Throws: ZenohError if declaration fails
    package func declareLivelinessToken(_ keyExpr: String) throws -> any ZenohLivelinessTokenHandle {
        guard let sess = session else {
            throw ZenohError.internalError("Session not open")
        }

        var tokenPtr: OpaquePointer?
        let result = keyExpr.withCString { keyExprCStr in
            zenoh_declare_liveliness_token(sess, keyExprCStr, &tokenPtr)
        }

        guard result >= 0, let tokenHandle = tokenPtr else {
            throw ZenohError.internalError("Failed to declare liveliness token: error code \(result)")
        }

        let token = LivelinessToken(handle: tokenHandle, session: self)
        resourceLock.lock()
        livelinessTokens.append(token)
        resourceLock.unlock()
        token.membership.join { [weak self, weak token] in
            if let token { self?.remove(token, from: \.livelinessTokens) }
        }
        return token
    }

    deinit {
        // Clean up session on deallocation
        try? close()
    }
}

// MARK: - Internal Subscriber Context

/// Internal context for passing Swift closures to C callbacks
private class SubscriberContext {
    let handler: (ZenohSample) -> Void

    init(handler: @escaping (ZenohSample) -> Void) {
        self.handler = handler
    }
}

/// C callback bridge that converts C callback to Swift closure
private func subscriberCallbackBridge(
    keyExpr: UnsafePointer<CChar>?,
    payload: UnsafePointer<UInt8>?,
    payloadLen: Int,
    attachment: UnsafePointer<UInt8>?,
    attachmentLen: Int,
    context: UnsafeMutableRawPointer?
) {
    guard let context = context else { return }

    let contextBox = Unmanaged<SubscriberContext>.fromOpaque(context)
    let subscriberContext = contextBox.takeUnretainedValue()

    // Convert C strings and data to Swift types
    let keyExprString = keyExpr.flatMap { String(cString: $0) } ?? ""

    let payloadData: Data
    if let payload = payload, payloadLen > 0 {
        payloadData = Data(bytes: payload, count: payloadLen)
    } else {
        payloadData = Data()
    }

    let attachmentData: Data?
    if let attachment = attachment, attachmentLen > 0 {
        attachmentData = Data(bytes: attachment, count: attachmentLen)
    } else {
        attachmentData = nil
    }

    // ZenohSample is the SwiftROS2Transport canonical type
    let sample = ZenohSample(keyExpr: keyExprString, payload: payloadData, attachment: attachmentData)

    // Invoke Swift handler
    subscriberContext.handler(sample)
}

// MARK: - Protocol Conformance Extensions

extension ZenohSubscriber: ZenohSubscriberHandle {}
extension LivelinessToken: ZenohLivelinessTokenHandle {}

// MARK: - Queryable / Query / Get (Services)

/// Internal context for passing a Swift queryable handler to the C closure.
private final class QueryableContext {
    let handler: @Sendable (any ZenohQueryHandle) -> Void
    let outstanding = OutstandingQueries()

    init(handler: @escaping @Sendable (any ZenohQueryHandle) -> Void) {
        self.handler = handler
    }
}

/// The queries of one queryable that Swift still holds a `zenoh_query_t*` for.
///
/// `zenoh_undeclare_queryable` frees every query the queryable has not
/// answered, so `ZenohQueryable.close()` first takes the pointer away from each
/// handle listed here. A reply after the close then throws instead of handing
/// the bridge a freed query.
///
/// The lock is held only for the bookkeeping below, never across a bridge
/// call: the queryable callback takes it, and an undeclare may wait for a
/// running callback.
final class OutstandingQueries: @unchecked Sendable {
    private struct WeakHandle {
        weak var handle: QueryHandleImpl?
    }

    private let lock = NSLock()
    private var closed = false
    private var handles: [ObjectIdentifier: WeakHandle] = [:]

    /// Lists `handle`. Returns `false` when the queryable is already closing:
    /// the caller must then invalidate the handle itself.
    func register(_ handle: QueryHandleImpl) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return false }
        handles[ObjectIdentifier(handle)] = WeakHandle(handle: handle)
        return true
    }

    func unregister(_ id: ObjectIdentifier) {
        lock.lock()
        handles[id] = nil
        lock.unlock()
    }

    /// Marks the queryable closing and returns the handles to invalidate. The
    /// caller invalidates and releases them after this returns, so that
    /// neither a reply in progress nor a handle's `deinit` runs under the lock.
    func close() -> [QueryHandleImpl] {
        lock.lock()
        defer { lock.unlock() }
        closed = true
        let live = handles.values.compactMap(\.handle)
        handles.removeAll()
        return live
    }

    /// Number of listed handles (tests only).
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return handles.count
    }
}

/// Internal context for passing Swift get callbacks (per-reply + finish) to
/// the C closure.
private final class GetContext {
    let handler: @Sendable (Result<ZenohSample, ZenohError>) -> Void
    let onFinish: @Sendable () -> Void

    init(
        handler: @escaping @Sendable (Result<ZenohSample, ZenohError>) -> Void,
        onFinish: @escaping @Sendable () -> Void
    ) {
        self.handler = handler
        self.onFinish = onFinish
    }
}

/// Concrete `ZenohQueryHandle` backed by a `zenoh_query_t*`. The bridge frees
/// the underlying query exactly once: on the first reply / replyError call, or
/// when the queryable is undeclared. After either, this wrapper holds no
/// pointer and further reply attempts throw.
///
/// `lock` is held for the whole bridge call, and `invalidate()` takes it too:
/// closing the queryable waits for a reply in progress and stops later ones,
/// so a reply never runs on a query the close has freed.
final class QueryHandleImpl: ZenohQueryHandle, @unchecked Sendable {
    let keyExpr: String
    let payload: Data
    let attachment: Data?

    private let lock = NSLock()
    private var queryHandle: OpaquePointer?
    private let outstanding: OutstandingQueries

    init(
        handle: OpaquePointer, keyExpr: String, payload: Data, attachment: Data?,
        outstanding: OutstandingQueries
    ) {
        self.queryHandle = handle
        self.keyExpr = keyExpr
        self.payload = payload
        self.attachment = attachment
        self.outstanding = outstanding
    }

    deinit {
        outstanding.unregister(ObjectIdentifier(self))
    }

    /// Takes the query pointer away without consuming it: the queryable is
    /// closing and its undeclare frees the query. Waits for a reply in progress.
    func invalidate() {
        lock.lock()
        queryHandle = nil
        lock.unlock()
    }

    /// Hands the query to `body`, which consumes it, under `lock`.
    private func consume(_ body: (OpaquePointer) -> Int8) throws -> Int8 {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = queryHandle else {
            throw ZenohError.invalidParameter("query already replied, or its queryable is closed")
        }
        // Mark consumed up-front; the C call frees the handle whether it
        // succeeds or fails.
        queryHandle = nil
        // Stay listed until the bridge call returns: a close that starts
        // meanwhile must find this handle and wait for `lock`.
        defer { outstanding.unregister(ObjectIdentifier(self)) }
        return body(handle)
    }

    func reply(payload: Data, attachment: Data?) throws {
        let result = try consume { handle in
            payload.withUnsafeBytes { payloadPtr -> Int8 in
                let payloadBase = payloadPtr.baseAddress?.assumingMemoryBound(to: UInt8.self)
                if let attachment = attachment {
                    return attachment.withUnsafeBytes { attPtr in
                        zenoh_query_reply(
                            handle,
                            payloadBase,
                            payload.count,
                            attPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                            attachment.count
                        )
                    }
                } else {
                    return zenoh_query_reply(handle, payloadBase, payload.count, nil, 0)
                }
            }
        }

        if result < 0 {
            throw ZenohError.internalError("zenoh_query_reply failed: error code \(result)")
        }
    }

    func replyError(message: String) throws {
        let result = try consume { handle in
            message.withCString { ptr -> Int8 in
                zenoh_query_reply_err(handle, ptr, strlen(ptr))
            }
        }

        if result < 0 {
            throw ZenohError.internalError("zenoh_query_reply_err failed: error code \(result)")
        }
    }
}

/// Represents a declared queryable handle. Mirrors `ZenohSubscriber`.
package final class ZenohQueryable: ZenohQueryableHandle {
    fileprivate let membership = EntityMembership()
    private var handle: OpaquePointer?
    private weak var session: ZenohClient?
    private var contextBox: Unmanaged<QueryableContext>?
    private let lock = NSLock()
    private let outstanding: OutstandingQueries

    fileprivate init(
        handle: OpaquePointer,
        session: ZenohClient,
        contextBox: Unmanaged<QueryableContext>
    ) {
        self.handle = handle
        self.session = session
        self.contextBox = contextBox
        self.outstanding = contextBox.takeUnretainedValue().outstanding
    }

    /// Number of queries Swift still holds a pointer for (tests only).
    var outstandingQueryCount: Int { outstanding.count }

    package func close() throws {
        // Only one caller undeclares, as in ZenohSubscriber.close().
        lock.lock()
        let taken = handle
        handle = nil
        lock.unlock()
        guard let h = taken else {
            throw ZenohError.internalError("Queryable already closed")
        }
        defer { membership.end() }

        // The undeclare below frees every unanswered query. Take the pointers
        // away from the handles first: this waits for replies in progress and
        // makes later ones throw. A query that arrives from here on gets a
        // handle that is invalid from the start.
        for query in outstanding.close() {
            query.invalidate()
        }

        // Always release Swift-side resources, even if the C-side undeclare
        // fails, so we don't leak the retained context box.
        defer {
            contextBox?.release()
            contextBox = nil
        }

        guard let sess = session, let sessionHandle = sess.sessionHandle else {
            throw ZenohError.internalError("Session is no longer valid")
        }

        var mutableHandle: OpaquePointer? = h
        let result = zenoh_undeclare_queryable(sessionHandle, &mutableHandle)
        if result < 0 {
            throw ZenohError.internalError("Failed to undeclare queryable: error code \(result)")
        }
    }

    deinit {
        try? close()
    }
}

/// C bridge for the queryable callback. Reconstructs Swift types and calls the
/// user handler with a `QueryHandleImpl` wrapping the bridge-owned query.
private func queryableCallbackBridge(
    query: OpaquePointer?,
    keyExpr: UnsafePointer<CChar>?,
    payload: UnsafePointer<UInt8>?,
    payloadLen: Int,
    attachment: UnsafePointer<UInt8>?,
    attachmentLen: Int,
    context: UnsafeMutableRawPointer?
) {
    guard let query = query, let context = context else { return }

    let contextBox = Unmanaged<QueryableContext>.fromOpaque(context)
    let queryableContext = contextBox.takeUnretainedValue()

    let keyExprString = keyExpr.flatMap { String(cString: $0) } ?? ""

    let payloadData: Data
    if let payload = payload, payloadLen > 0 {
        payloadData = Data(bytes: payload, count: payloadLen)
    } else {
        payloadData = Data()
    }

    let attachmentData: Data?
    if let attachment = attachment, attachmentLen > 0 {
        attachmentData = Data(bytes: attachment, count: attachmentLen)
    } else {
        attachmentData = nil
    }

    let queryHandle = QueryHandleImpl(
        handle: query,
        keyExpr: keyExprString,
        payload: payloadData,
        attachment: attachmentData,
        outstanding: queryableContext.outstanding
    )
    if !queryableContext.outstanding.register(queryHandle) {
        // The queryable is closing: its undeclare frees this query.
        queryHandle.invalidate()
    }

    queryableContext.handler(queryHandle)
}

/// C bridge for per-reply notifications from a get. Builds a `ZenohSample` (or
/// a `ZenohError` for error replies) and dispatches to the Swift handler.
private func getReplyBridge(
    keyExpr: UnsafePointer<CChar>?,
    payload: UnsafePointer<UInt8>?,
    payloadLen: Int,
    attachment: UnsafePointer<UInt8>?,
    attachmentLen: Int,
    isError: Bool,
    context: UnsafeMutableRawPointer?
) {
    guard let context = context else { return }

    let contextBox = Unmanaged<GetContext>.fromOpaque(context)
    let getContext = contextBox.takeUnretainedValue()

    let keyExprString = keyExpr.flatMap { String(cString: $0) } ?? ""

    let payloadData: Data
    if let payload = payload, payloadLen > 0 {
        payloadData = Data(bytes: payload, count: payloadLen)
    } else {
        payloadData = Data()
    }

    let attachmentData: Data?
    if let attachment = attachment, attachmentLen > 0 {
        attachmentData = Data(bytes: attachment, count: attachmentLen)
    } else {
        attachmentData = nil
    }

    if isError {
        let message = String(data: payloadData, encoding: .utf8) ?? "<non-UTF8 error payload>"
        getContext.handler(.failure(.queryReplyError(message)))
    } else {
        let sample = ZenohSample(keyExpr: keyExprString, payload: payloadData, attachment: attachmentData)
        getContext.handler(.success(sample))
    }
}

/// C bridge for the closure-drop signal. Fires exactly once per get when the
/// reply closure is dropped (after the final reply or the timeout). Also
/// frees the retained Swift context box.
private func getFinishBridge(context: UnsafeMutableRawPointer?) {
    guard let context = context else { return }

    let contextBox = Unmanaged<GetContext>.fromOpaque(context)
    let getContext = contextBox.takeUnretainedValue()
    getContext.onFinish()
    contextBox.release()
}

extension ZenohClient {
    // MARK: - Queryable

    /// Declares a queryable on the given key expression. Mirrors `subscribe`.
    package func declareQueryable(
        _ keyExpr: String,
        handler: @escaping @Sendable (any ZenohQueryHandle) -> Void
    ) throws -> any ZenohQueryableHandle {
        guard let sess = sessionHandle else {
            throw ZenohError.invalidParameter("Session not open")
        }

        let contextBox = Unmanaged.passRetained(QueryableContext(handler: handler))
        let context = UnsafeMutableRawPointer(contextBox.toOpaque())

        var queryablePtr: OpaquePointer?
        let result = keyExpr.withCString { keyExprCStr in
            zenoh_declare_queryable(sess, keyExprCStr, queryableCallbackBridge, context, &queryablePtr)
        }

        guard result >= 0, let queryableHandle = queryablePtr else {
            contextBox.release()
            throw ZenohError.internalError("Failed to declare queryable: error code \(result)")
        }

        let queryable = ZenohQueryable(handle: queryableHandle, session: self, contextBox: contextBox)
        resourceLock.lock()
        queryables.append(queryable)
        resourceLock.unlock()
        queryable.membership.join { [weak self, weak queryable] in
            if let queryable { self?.remove(queryable, from: \.queryables) }
        }
        return queryable
    }

    // MARK: - Get

    /// Issues a query (Service Client side) against the given key expression.
    package func get(
        keyExpr: String,
        payload: Data?,
        attachment: Data?,
        timeoutMs: UInt32,
        handler: @escaping @Sendable (Result<ZenohSample, ZenohError>) -> Void,
        onFinish: @escaping @Sendable () -> Void
    ) throws {
        guard let sess = sessionHandle else {
            throw ZenohError.invalidParameter("Session not open")
        }

        let contextBox = Unmanaged.passRetained(GetContext(handler: handler, onFinish: onFinish))
        let context = UnsafeMutableRawPointer(contextBox.toOpaque())

        let result = keyExpr.withCString { keyExprCStr -> Int8 in
            withOptionalUnsafeBytes(payload) { payloadPtr, payloadLen in
                withOptionalUnsafeBytes(attachment) { attachmentPtr, attachmentLen in
                    zenoh_get(
                        sess,
                        keyExprCStr,
                        payloadPtr,
                        payloadLen,
                        attachmentPtr,
                        attachmentLen,
                        timeoutMs,
                        getReplyBridge,
                        getFinishBridge,
                        context
                    )
                }
            }
        }

        try throwIfGetFailed(result)
    }

    package func getHistory(
        keyExpr: String,
        parameters: String,
        timeoutMs: UInt32,
        handler: @escaping @Sendable (Result<ZenohSample, ZenohError>) -> Void,
        onFinish: @escaping @Sendable () -> Void
    ) throws {
        guard let sess = sessionHandle else {
            throw ZenohError.invalidParameter("Session not open")
        }

        let contextBox = Unmanaged.passRetained(GetContext(handler: handler, onFinish: onFinish))
        let context = UnsafeMutableRawPointer(contextBox.toOpaque())

        let result = keyExpr.withCString { keyExprCStr in
            parameters.withCString { parametersCStr in
                zenoh_get_history(
                    sess, keyExprCStr, parametersCStr, timeoutMs, getReplyBridge, getFinishBridge, context)
            }
        }
        try throwIfGetFailed(result)
    }

    private func throwIfGetFailed(_ result: Int8) throws {
        if result < 0 {
            // The bridge calls the finish handler whenever zenoh-pico drops the
            // closure, which includes the failure path of z_get. Releasing
            // here would double-free the box, so we leave it to the C drop
            // hook. Instead surface the error to Swift.
            if result == ZENOH_ERROR_SESSION_CLOSED {
                // Mirror ZenohDeclaredPublisher.put: clear the session pointer so
                // higher layers see `sessionDisconnected` and can transition
                // to the unhealthy / reconnect path.
                session = nil
                throw ZenohError.sessionDisconnected("Router connection lost")
            }
            if result == ZENOH_ERROR_TRANSPORT_LOST {
                // Router lost, session still open: keep it for close()
                throw ZenohError.sessionDisconnected("Router connection lost")
            }
            throw ZenohError.internalError("zenoh_get failed: error code \(result)")
        }
    }
}

/// Helper that runs `body` with `(ptr, count)` for an optional `Data`,
/// or `(nil, 0)` if the data is nil/empty.
private func withOptionalUnsafeBytes<R>(
    _ data: Data?,
    _ body: (UnsafePointer<UInt8>?, Int) -> R
) -> R {
    guard let data = data, !data.isEmpty else {
        return body(nil, 0)
    }
    return data.withUnsafeBytes { raw in
        body(raw.baseAddress?.assumingMemoryBound(to: UInt8.self), data.count)
    }
}

// MARK: - Liveliness Queries

extension ZenohClient {
    /// Query the liveliness tokens alive on the network that match `keyExpr`.
    ///
    /// `handler` receives one sample per token (its key expression is the token);
    /// `onFinish` fires once after the last reply. zenoh-pico finishes a liveliness
    /// query when the router has sent the current tokens, not at `timeoutMs`, so
    /// callers that need a deadline enforce it themselves.
    package func livelinessGet(
        keyExpr: String,
        timeoutMs: UInt32,
        handler: @escaping @Sendable (Result<ZenohSample, ZenohError>) -> Void,
        onFinish: @escaping @Sendable () -> Void
    ) throws {
        guard let sess = sessionHandle else {
            throw ZenohError.invalidParameter("Session not open")
        }

        let contextBox = Unmanaged.passRetained(GetContext(handler: handler, onFinish: onFinish))
        let context = UnsafeMutableRawPointer(contextBox.toOpaque())

        let result = keyExpr.withCString { keyExprCStr in
            zenoh_liveliness_get(sess, keyExprCStr, timeoutMs, getReplyBridge, getFinishBridge, context)
        }

        if result < 0 {
            // As in `get`: the bridge has already fired the finish handler, which
            // releases the context box.
            if result == ZENOH_ERROR_TRANSPORT_LOST || result == ZENOH_ERROR_SESSION_CLOSED {
                throw ZenohError.sessionDisconnected("Router connection lost")
            }
            throw ZenohError.internalError("zenoh_liveliness_get failed: error code \(result)")
        }
    }
}
