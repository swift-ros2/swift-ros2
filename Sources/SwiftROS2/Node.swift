// Node.swift
// ROS 2 Node: creates publishers, subscribers, services, and actions

import Foundation
import SwiftROS2CDR
import SwiftROS2Messages
import SwiftROS2Transport
import SwiftROS2Wire

/// ROS 2 node — owns publishers, subscribers, services, and actions
///
/// ```swift
/// let node = try await ctx.createNode(name: "sensor_node", namespace: "/ios")
/// let pub = try await node.createPublisher(Imu.self, topic: "imu")
/// let sub = try await node.createSubscription(Imu.self, topic: "imu")
/// ```
public final class ROS2Node: @unchecked Sendable {
    public let name: String
    public let namespace: String
    public let fullyQualifiedName: String

    let context: ROS2Context
    private let session: any TransportSession

    private var entities: [any NodeEntity] = []
    private let lock = NSLock()

    let parameterStore: ParameterStore = ParameterStore()
    private var parameterEventPublisher: ROS2Publisher<ParameterEvent>?
    private var parameterEventPublisherTask: Task<ROS2Publisher<ParameterEvent>, Error>?

    init(name: String, namespace: String, context: ROS2Context, session: any TransportSession) {
        self.name = name
        self.namespace = namespace
        self.fullyQualifiedName = namespace.hasSuffix("/") ? "\(namespace)\(name)" : "\(namespace)/\(name)"
        self.context = context
        self.session = session
    }

    // MARK: - Publisher

    /// Create a publisher for a message type
    public func createPublisher<M: CDREncodable & ROS2MessageType>(
        _ messageType: M.Type,
        topic: String,
        qos: QoSProfile = .sensorData
    ) async throws -> ROS2Publisher<M> {
        let fullTopic = buildFullTopic(topic)
        let typeInfo = M.typeInfo(for: context.distro)
        let transportQoS = qos.toTransportQoS()
        let effectiveTypeHash = context.distro.supportsTypeHash ? typeInfo.typeHash : nil

        let transportPub: any TransportPublisher
        if let scoped = session as? NodeScopedSession {
            transportPub = try scoped.createPublisher(
                topic: fullTopic,
                typeName: typeInfo.typeName,
                typeHash: effectiveTypeHash,
                qos: transportQoS,
                nodeName: name,
                nodeNamespace: namespace
            )
        } else {
            transportPub = try session.createPublisher(
                topic: fullTopic,
                typeName: typeInfo.typeName,
                typeHash: effectiveTypeHash,
                qos: transportQoS
            )
        }

        let publisher = ROS2Publisher<M>(
            transportPublisher: transportPub,
            distro: context.distro
        )
        append(publisher)
        return publisher
    }

    // MARK: - Subscription

    /// Create a subscription for a message type (AsyncStream-based)
    ///
    /// The subscription uses ``SubscriptionDelivery/stream``; attach a handler with
    /// ``ROS2Subscription/onMessage(_:)`` or iterate ``ROS2Subscription/messages``.
    public func createSubscription<M: CDRDecodable & ROS2MessageType>(
        _ messageType: M.Type,
        topic: String,
        qos: QoSProfile = .sensorData
    ) async throws -> ROS2Subscription<M> {
        try makeSubscription(
            messageType, topic: topic, qos: qos, delivery: .stream, options: SubscriptionOptions(), handler: nil)
    }

    /// Creates a subscription with the given delivery mode.
    ///
    /// With `.stream` this is ``createSubscription(_:topic:qos:)``. With `.latestOnly`,
    /// attach the handler with ``ROS2Subscription/onMessage(_:)``; the newest message
    /// that arrived before that is delivered once the handler is set.
    public func createSubscription<M: CDRDecodable & ROS2MessageType>(
        _ type: M.Type, topic: String, qos: QoSProfile, delivery: SubscriptionDelivery
    ) async throws -> ROS2Subscription<M> {
        try makeSubscription(
            type, topic: topic, qos: qos, delivery: delivery, options: SubscriptionOptions(), handler: nil)
    }

    /// Creates a subscription whose handler is attached before the transport subscriber
    /// exists, so no message is missed between creation and attachment, including a
    /// transient-local sample replayed during creation.
    ///
    /// With `.stream` the handler runs on the transport's receive thread after the message
    /// is yielded into ``ROS2Subscription/messages``, which still buffers the newest 100
    /// messages whether or not anyone reads it. With `.latestOnly` it runs on the
    /// subscription's delivery queue, never concurrently with itself, newest message only.
    /// ``ROS2Subscription/onMessage(_:)`` replaces the handler.
    public func createSubscription<M: CDRDecodable & ROS2MessageType>(
        _ type: M.Type, topic: String, qos: QoSProfile, delivery: SubscriptionDelivery,
        handler: @escaping @Sendable (M) -> Void
    ) async throws -> ROS2Subscription<M> {
        try makeSubscription(
            type, topic: topic, qos: qos, delivery: delivery, options: SubscriptionOptions(), handler: handler)
    }

    /// Creates the subscription of ``createSubscription(_:topic:qos:delivery:handler:)`` with
    /// `options`, for example a longer wait for a large latched message on wire Zenoh.
    public func createSubscription<M: CDRDecodable & ROS2MessageType>(
        _ type: M.Type, topic: String, qos: QoSProfile, delivery: SubscriptionDelivery,
        options: SubscriptionOptions, handler: @escaping @Sendable (M) -> Void
    ) async throws -> ROS2Subscription<M> {
        try makeSubscription(type, topic: topic, qos: qos, delivery: delivery, options: options, handler: handler)
    }

    /// The one implementation behind the four `createSubscription` overloads. The
    /// subscription, with its delivery mode and handler, exists before the transport
    /// subscriber, so a sample delivered during `createSubscriber` finds the handler.
    private func makeSubscription<M: CDRDecodable & ROS2MessageType>(
        _ messageType: M.Type,
        topic: String,
        qos: QoSProfile,
        delivery: SubscriptionDelivery,
        options: SubscriptionOptions,
        handler userHandler: (@Sendable (M) -> Void)?
    ) throws -> ROS2Subscription<M> {
        let fullTopic = buildFullTopic(topic)
        let typeInfo = M.typeInfo(for: context.distro)
        var transportQoS = qos.toTransportQoS()
        if delivery == .latestOnly {
            // The mailbox keeps one message, so the reader needs only one. History depth is not
            // a matching policy; reliability and durability pass through.
            transportQoS = TransportQoS(
                reliability: transportQoS.reliability,
                durability: transportQoS.durability,
                history: .keepLast(1)
            )
        }
        let effectiveTypeHash = context.distro.supportsTypeHash ? typeInfo.typeHash : nil

        let subscription = ROS2Subscription<M>(
            topic: fullTopic,
            delivery: delivery,
            handler: userHandler,
            distro: context.distro
        )

        let handler: @Sendable (Data, UInt64) -> Void = { [weak subscription] data, _ in
            subscription?.receivePayload(data)
        }

        let transportSub = try makeTransportSubscriber(
            topic: fullTopic, typeName: typeInfo.typeName, typeHash: effectiveTypeHash, qos: transportQoS,
            options: options.transportOptions, handler: handler)
        subscription.setTransportSubscriber(transportSub)
        append(subscription)
        return subscription
    }

    /// Creates a subscription that delivers every message of `topic` as its serialized bytes,
    /// for a topic whose type is known by name only: to measure it, to record it, or to decode
    /// the messages it needs later.
    ///
    /// The handler runs on the transport's receive thread and must not block: on wire Zenoh,
    /// about 3 s can cost the session. Let it count, or keep what it wants, and decode on a
    /// queue of your own with ``ROS2RawMessage/decode(as:)``.
    ///
    /// Like every subscription it only receives from publishers whose QoS it accepts; on DDS
    /// one that asks for more than they offer gets nothing, silently. ``ROS2Context/graph()``
    /// says what they offer.
    ///
    /// - Parameters:
    ///   - topic: Topic name (can be relative to node namespace)
    ///   - typeName: The type of the topic's messages as ``ROS2Context/graph()`` names it:
    ///     `package/msg/Name`, and for the topics beside services and actions
    ///     `package/srv/Name_Event` and `package/action/Name_FeedbackMessage`. With a name of
    ///     another form nothing arrives.
    ///   - typeHash: The type's hash (`RIHS01_…`), to take only messages of exactly this version
    ///     of the type. Without it the subscription takes every version. Only wire Zenoh tells
    ///     them apart, from Jazzy on.
    ///   - qos: Quality of Service profile
    ///   - options: Settings that are not QoS
    ///   - handler: Called with every message
    /// - Throws: ``TransportError/unsupportedFeature(_:)`` on RCL over `rmw_zenoh_cpp`, for a
    ///   type whose support is not in the build.
    public func createRawSubscription(
        topic: String, typeName: String, typeHash: String? = nil, qos: QoSProfile = .sensorData,
        options: SubscriptionOptions = SubscriptionOptions(),
        handler: @escaping @Sendable (ROS2RawMessage) -> Void
    ) async throws -> ROS2RawSubscription {
        let fullTopic = buildFullTopic(topic)
        let subscription = ROS2RawSubscription(
            topic: fullTopic, typeName: typeName, distro: context.distro, handler: handler)
        var transportOptions = options.transportOptions
        transportOptions.matchesAnyTypeHash = true
        let transportSub = try makeTransportSubscriber(
            topic: fullTopic, typeName: typeName, typeHash: context.distro.supportsTypeHash ? typeHash : nil,
            qos: qos.toTransportQoS(), options: transportOptions
        ) { [weak subscription] data, sourceTimestamp in
            subscription?.receivePayload(data, sourceTimestamp: sourceTimestamp)
        }
        subscription.setTransportSubscriber(transportSub)
        append(subscription)
        return subscription
    }

    private func makeTransportSubscriber(
        topic: String, typeName: String, typeHash: String?, qos: TransportQoS, options: TransportSubscriberOptions,
        handler: @escaping @Sendable (Data, UInt64) -> Void
    ) throws -> any TransportSubscriber {
        guard let scoped = session as? NodeScopedSession else {
            return try session.createSubscriber(
                topic: topic, typeName: typeName, typeHash: typeHash, qos: qos, handler: handler)
        }
        return try scoped.createSubscriber(
            topic: topic, typeName: typeName, typeHash: typeHash, qos: qos, nodeName: name,
            nodeNamespace: namespace, options: options, handler: handler)
    }

    // MARK: - Service

    /// Create a service server for a specific ``ROS2ServiceType``.
    ///
    /// The handler closure receives a typed request and returns a typed
    /// response. Throwing from the handler surfaces to the caller as a
    /// ``ServiceError/handlerFailed(_:)`` (Zenoh) or as a dropped reply
    /// (DDS) — see the swift-ros2 docs for the per-transport contract.
    public func createService<S: ROS2ServiceType>(
        _ serviceType: S.Type,
        name: String,
        qos: QoSProfile = .servicesDefault,
        handler: @escaping @Sendable (S.Request) async throws -> S.Response
    ) async throws -> ROS2Service<S> {
        let fullName = buildFullTopic(name)
        let typeInfo = S.typeInfo(for: context.distro)
        let transportQoS = qos.toTransportQoS()
        let supportsHash = context.distro.supportsTypeHash
        let distro = context.distro
        let requestHash = supportsHash ? typeInfo.requestTypeHash : nil
        let responseHash = supportsHash ? typeInfo.responseTypeHash : nil
        let serviceHash = supportsHash ? typeInfo.serviceTypeHash : nil

        // Wrap the typed user handler in a CDR-bytes handler the transport
        // can call without knowing about S.Request / S.Response.
        let cdrHandler: @Sendable (Data) async throws -> Data = { reqData in
            let decoder: CDRDecoder
            do {
                decoder = try CDRDecoder(data: reqData, distro: distro)
            } catch {
                throw ServiceError.requestDecodingFailed(error.localizedDescription)
            }
            let typedRequest: S.Request
            do {
                typedRequest = try S.Request(from: decoder)
            } catch {
                throw ServiceError.requestDecodingFailed(error.localizedDescription)
            }
            let typedResponse = try await handler(typedRequest)
            let encoder = CDREncoder(distro: distro)
            encoder.writeEncapsulationHeader()
            do {
                try typedResponse.encode(to: encoder)
            } catch {
                throw ServiceError.responseEncodingFailed(error.localizedDescription)
            }
            return encoder.getData()
        }

        let transportSvc: any TransportService
        if let scoped = session as? NodeScopedSession {
            transportSvc = try scoped.createServiceServer(
                name: fullName,
                serviceTypeName: typeInfo.serviceName,
                requestTypeHash: requestHash,
                responseTypeHash: responseHash,
                serviceTypeHash: serviceHash,
                qos: transportQoS,
                nodeName: self.name,
                nodeNamespace: namespace,
                handler: cdrHandler
            )
        } else {
            transportSvc = try session.createServiceServer(
                name: fullName,
                serviceTypeName: typeInfo.serviceName,
                requestTypeHash: requestHash,
                responseTypeHash: responseHash,
                qos: transportQoS,
                handler: cdrHandler
            )
        }

        let service = ROS2Service<S>(transport: transportSvc)
        append(service)
        return service
    }

    /// Create a service client for a specific ``ROS2ServiceType``.
    public func createClient<S: ROS2ServiceType>(
        _ serviceType: S.Type,
        name: String,
        qos: QoSProfile = .servicesDefault
    ) async throws -> ROS2Client<S> {
        let client = ROS2Client<S>(
            transport: try makeTransportClient(name: name, typeInfo: S.typeInfo(for: context.distro), qos: qos),
            distro: context.distro)
        append(client)
        return client
    }

    /// Creates a client that sends requests and returns responses as serialized bytes, for a
    /// service whose type is known by name only.
    ///
    /// The bytes have to be messages of that type: write them, for example, from the definition
    /// that ``typeDescription(of:typeHash:fromNode:namespace:timeout:)`` returns.
    ///
    /// - Parameters:
    ///   - name: Service name (can be relative to node namespace)
    ///   - typeName: The type of the service, as `package/srv/Name`.
    ///   - typeHash: The hash of the service type (`RIHS01_…`), as ``ServiceInfo/Server/typeHash``
    ///     of the server in ``ROS2Context/graph()``. On wire Zenoh, from Jazzy on, a request
    ///     reaches a server only with the server's hash; elsewhere it changes nothing, and `nil`
    ///     does.
    ///   - qos: Quality of Service profile
    /// - Throws: ``TransportError/unsupportedFeature(_:)`` on RCL, for a type whose support is
    ///   not in the build.
    public func createRawClient(
        name: String, typeName: String, typeHash: String?, qos: QoSProfile = .servicesDefault
    ) async throws -> ROS2RawClient {
        let typeInfo = ROS2ServiceTypeInfo(
            serviceName: typeName, requestTypeName: "\(typeName)_Request", responseTypeName: "\(typeName)_Response",
            serviceTypeHash: typeHash)
        let client = ROS2RawClient(
            transport: try makeTransportClient(name: name, typeInfo: typeInfo, qos: qos), typeName: typeName)
        append(client)
        return client
    }

    /// A transport client that the node does not close by itself.
    func makeTransportClient(
        name: String, typeInfo: ROS2ServiceTypeInfo, qos: QoSProfile
    ) throws -> any TransportClient {
        let fullName = buildFullTopic(name)
        let transportQoS = qos.toTransportQoS()
        let typeInfo = context.distro.supportsTypeHash ? typeInfo : typeInfo.withoutTypeHashes
        guard let scoped = session as? NodeScopedSession else {
            return try session.createServiceClient(
                name: fullName, serviceTypeName: typeInfo.serviceName, requestTypeHash: typeInfo.requestTypeHash,
                responseTypeHash: typeInfo.responseTypeHash, qos: transportQoS)
        }
        return try scoped.createServiceClient(
            name: fullName, serviceTypeName: typeInfo.serviceName, requestTypeHash: typeInfo.requestTypeHash,
            responseTypeHash: typeInfo.responseTypeHash, serviceTypeHash: typeInfo.serviceTypeHash,
            qos: transportQoS, nodeName: self.name, nodeNamespace: namespace)
    }

    // MARK: - Action

    /// Create an action server for a specific ``ROS2Action``.
    public func createActionServer<H: ActionServerHandler>(
        _ actionType: H.Action.Type,
        name: String,
        qos: QoSProfile = .actionDefault,
        handler: H
    ) async throws -> ROS2ActionServer<H> {
        let fullName = buildFullTopic(name)
        let typeInfo = H.Action.typeInfo(for: context.distro)
        let transportQoS = qos.toTransportQoS()
        let hashes = roleTypeHashes(typeInfo)

        let serverHolder = WeakHolder<ROS2ActionServer<H>>()
        let handlers = ROS2ActionServer<H>.makeHandlers(
            distro: context.distro
        ) { serverHolder.value }
        let transportServer: any TransportActionServer
        if let scoped = session as? NodeScopedSession {
            transportServer = try scoped.createActionServer(
                name: fullName,
                actionTypeName: typeInfo.actionName,
                roleTypeHashes: hashes,
                qos: transportQoS,
                nodeName: self.name,
                nodeNamespace: namespace,
                handlers: handlers
            )
        } else {
            transportServer = try session.createActionServer(
                name: fullName,
                actionTypeName: typeInfo.actionName,
                roleTypeHashes: hashes,
                qos: transportQoS,
                handlers: handlers
            )
        }
        let server = ROS2ActionServer<H>(
            transport: transportServer,
            handler: handler,
            distro: context.distro
        )
        serverHolder.value = server
        append(server)
        return server
    }

    /// Create an action client for a specific ``ROS2Action``.
    public func createActionClient<A: ROS2Action>(
        _ actionType: A.Type,
        name: String,
        qos: QoSProfile = .actionDefault
    ) async throws -> ROS2ActionClient<A> {
        let fullName = buildFullTopic(name)
        let typeInfo = A.typeInfo(for: context.distro)
        let transportQoS = qos.toTransportQoS()
        let hashes = roleTypeHashes(typeInfo)

        let transportClient: any TransportActionClient
        if let scoped = session as? NodeScopedSession {
            transportClient = try scoped.createActionClient(
                name: fullName,
                actionTypeName: typeInfo.actionName,
                roleTypeHashes: hashes,
                qos: transportQoS,
                nodeName: self.name,
                nodeNamespace: namespace
            )
        } else {
            transportClient = try session.createActionClient(
                name: fullName,
                actionTypeName: typeInfo.actionName,
                roleTypeHashes: hashes,
                qos: transportQoS
            )
        }
        let client = ROS2ActionClient<A>(
            transport: transportClient,
            distro: context.distro
        )
        append(client)
        return client
    }

    // MARK: - Lifecycle

    /// Destroy this node and release all resources
    ///
    /// Closes the node's publishers, subscriptions, services, clients, action
    /// servers and action clients, then unregisters the node, and returns once
    /// all of that is done.
    ///
    /// Like ``ROS2Context/shutdown()``, the closes run on the context's serial
    /// teardown queue, after any teardown of the context that started earlier,
    /// so a close that blocks on a stalled transport never holds a thread of
    /// the cooperative pool.
    ///
    /// Do not block a swift-ros2 callback until a teardown of the same context
    /// finishes. If a close of that context that runs ahead of the teardown
    /// waits for the callback, as a publisher close does for an
    /// `onMatchedSubscriptionsChanged` handler call that is running, neither
    /// ever finishes.
    public func destroy() async {
        await context.teardownQueue.run { [self] in
            closeEntitiesAndUnregister()
        }
    }

    /// Closes every entity of the node, then unregisters it.
    ///
    /// Blocking: the transport calls run on the calling thread. Only called on
    /// the context's teardown queue, by ``destroy()`` and
    /// ``ROS2Context/shutdown()``, which the precondition enforces.
    func closeEntitiesAndUnregister() {
        context.teardownQueue.assertOnQueue()
        // Kind by kind (publishers, subscriptions, services, clients, action
        // servers, action clients), each kind in creation order.
        let taken = takeAllEntities()
        for kind in NodeEntityKind.allCases {
            for entity in taken where entity.nodeEntityKind == kind {
                try? entity.closeEntity()
            }
        }
        session.unregisterNode(name: name, namespace: namespace)
    }

    // MARK: - Private (synchronous lock helpers)

    private func append(_ entity: any NodeEntity) {
        lock.lock()
        entities.append(entity)
        lock.unlock()
        entity.membership.join { [weak self, weak entity] in
            if let entity { self?.remove(entity) }
        }
    }

    /// Takes an entity that has closed off the list.
    private func remove(_ entity: any NodeEntity) {
        lock.lock()
        entities.removeAll { $0 === entity }
        lock.unlock()
    }

    private func takeAllEntities() -> [any NodeEntity] {
        lock.lock()
        let taken = entities
        entities.removeAll()
        lock.unlock()
        return taken
    }

    // MARK: - Helpers

    /// The per-role type hashes of an action: the ones `typeInfo` carries and the
    /// fixed `action_msgs` ones, or none on a distribution without type hashes.
    private func roleTypeHashes(_ typeInfo: ROS2ActionTypeInfo) -> ActionRoleTypeHashes {
        let supportsHash = context.distro.supportsTypeHash
        return ActionRoleTypeHashes(
            sendGoalRequest: supportsHash ? typeInfo.sendGoalRequestTypeHash : nil,
            sendGoalResponse: supportsHash ? typeInfo.sendGoalResponseTypeHash : nil,
            cancelGoalRequest: supportsHash ? CancelGoalSrv.typeInfo.requestTypeHash : nil,
            cancelGoalResponse: supportsHash ? CancelGoalSrv.typeInfo.responseTypeHash : nil,
            getResultRequest: supportsHash ? typeInfo.getResultRequestTypeHash : nil,
            getResultResponse: supportsHash ? typeInfo.getResultResponseTypeHash : nil,
            feedbackMessage: supportsHash ? typeInfo.feedbackMessageTypeHash : nil,
            statusArray: supportsHash ? GoalStatusArray.typeInfo.typeHash : nil,
            sendGoalService: supportsHash ? typeInfo.sendGoalServiceTypeHash : nil,
            cancelGoalService: supportsHash ? CancelGoalSrv.typeInfo.serviceTypeHash : nil,
            getResultService: supportsHash ? typeInfo.getResultServiceTypeHash : nil
        )
    }

    private func buildFullTopic(_ topic: String) -> String {
        if topic.hasPrefix("/") {
            return topic
        }
        let ns = namespace.hasSuffix("/") ? namespace : namespace + "/"
        return "\(ns)\(topic)"
    }
}

extension ROS2Node {
    /// Installs the per-node emitter so the store's `declare` / `set*` /
    /// `undeclare` operations route the resulting `ParameterEvent` out the
    /// `/parameter_events` topic. Called from `startParameterServices()`
    /// so the emitter is wired whether the node was created with
    /// `ROS2NodeOptions.startParameterServices = true` (auto-start path)
    /// or whether the caller opted out and later invoked
    /// `node.startParameterServices()` manually.
    internal func installParameterEventEmitter() async {
        let fqn = self.fullyQualifiedName
        await parameterStore.setEventEmitter { [weak self] event in
            guard let self = self else { return }
            var stamped = event
            stamped.node = fqn
            Task { await self.dispatchParameterEvent(stamped) }
        }
    }

    /// Lazily creates the `/parameter_events` publisher on first emission
    /// and forwards the event. The publisher is appended to `publishers`
    /// so `destroy()` closes it like any other.
    private func dispatchParameterEvent(_ event: ParameterEvent) async {
        do {
            let pub = try await ensureParameterEventPublisher()
            try pub.publish(event)
        } catch {
            // Silent drop: emitting a parameter event must never throw out
            // of a parameter mutation. The store has already committed.
        }
    }

    /// Single-flight publisher creation. Concurrent callers share the same
    /// in-flight `Task`, so `createPublisher` runs at most once and we
    /// never end up with a "loser" publisher leaked into `publishers`.
    private func ensureParameterEventPublisher() async throws -> ROS2Publisher<ParameterEvent> {
        // Fast path: already created.
        lock.lock()
        if let p = parameterEventPublisher {
            lock.unlock()
            return p
        }
        // Slow path: piggyback on an in-flight creation if one is running,
        // otherwise become the creator.
        if let inflight = parameterEventPublisherTask {
            lock.unlock()
            return try await inflight.value
        }
        let task = Task<ROS2Publisher<ParameterEvent>, Error> { [weak self] in
            guard let self = self else { throw ParameterEventPublisherError.nodeDeallocated }
            return try await self.createPublisher(
                ParameterEvent.self,
                topic: "/parameter_events",
                qos: .parameterEvents
            )
        }
        parameterEventPublisherTask = task
        lock.unlock()

        do {
            let pub = try await task.value
            lock.lock()
            parameterEventPublisher = pub
            parameterEventPublisherTask = nil
            lock.unlock()
            return pub
        } catch {
            lock.lock()
            parameterEventPublisherTask = nil
            lock.unlock()
            throw error
        }
    }
}

private enum ParameterEventPublisherError: Error {
    case nodeDeallocated
}

/// The kinds of entity a node owns, in the order its teardown closes them.
enum NodeEntityKind: CaseIterable {
    case publisher, subscription, service, client, actionServer, actionClient
}

/// An entity a ``ROS2Node`` owns and closes when the node is destroyed.
protocol NodeEntity: AnyObject, Sendable {
    var nodeEntityKind: NodeEntityKind { get }
    /// The entity's place in the node's list; it ends when the app cancels the entity.
    var membership: EntityMembership { get }
    func closeEntity() throws
}
