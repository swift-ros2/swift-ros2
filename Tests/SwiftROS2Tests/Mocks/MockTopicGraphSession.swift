import Foundation
import SwiftROS2Transport

/// A ``MockTransportSession`` that also has a graph, for the umbrella's graph tests:
/// `publisherEndpoints()` returns `endpoints` and `graphSnapshot()` adds `subscriptions` and
/// `serviceServers`, or both throw `graphError` when set.
final class MockTopicGraphSession: MockTransportSession, TopicGraphSession, @unchecked Sendable {
    private let graphLock = NSLock()
    private var _endpoints: [GraphTopicEndpoint] = []
    private var _subscriptions: [GraphTopicEndpoint] = []
    private var _serviceServers: [GraphServiceServer] = []
    private var _graphError: TransportError?
    private var _graphCalls = 0

    var endpoints: [GraphTopicEndpoint] {
        get { graphLock.withLock { _endpoints } }
        set { graphLock.withLock { _endpoints = newValue } }
    }

    var subscriptions: [GraphTopicEndpoint] {
        get { graphLock.withLock { _subscriptions } }
        set { graphLock.withLock { _subscriptions = newValue } }
    }

    var serviceServers: [GraphServiceServer] {
        get { graphLock.withLock { _serviceServers } }
        set { graphLock.withLock { _serviceServers = newValue } }
    }

    var graphError: TransportError? {
        get { graphLock.withLock { _graphError } }
        set { graphLock.withLock { _graphError = newValue } }
    }

    var graphCalls: Int { graphLock.withLock { _graphCalls } }

    func publisherEndpoints() async throws -> [GraphTopicEndpoint] {
        let (endpoints, error) = graphLock.withLock { () -> ([GraphTopicEndpoint], TransportError?) in
            _graphCalls += 1
            return (_endpoints, _graphError)
        }
        if let error { throw error }
        return endpoints
    }

    func graphSnapshot() async throws -> GraphSnapshot {
        GraphSnapshot(
            publishers: try await publisherEndpoints(), subscriptions: subscriptions, serviceServers: serviceServers)
    }
}
