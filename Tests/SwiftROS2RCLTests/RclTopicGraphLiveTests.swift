#if SWIFT_ROS2_RCL
    import CRclBridge
    import Foundation
    import SwiftROS2
    import enum SwiftROS2ExampleInterfaces.TriggerSrv
    import SwiftROS2TestFixtures
    import SwiftROS2Transport
    import XCTest

    /// The QoS values `crcl_graph_publishers` reports are the ones the RCL session maps.
    final class RclGraphConstantsTests: XCTestCase {
        func testSwiftRmwConstantsMatchTheBridge() {
            XCTAssertEqual(Int32(CRCL_RMW_RELIABILITY_RELIABLE), RclGraphEndpointRecord.rmwReliabilityReliable)
            XCTAssertEqual(Int32(CRCL_RMW_RELIABILITY_BEST_EFFORT), RclGraphEndpointRecord.rmwReliabilityBestEffort)
            XCTAssertEqual(
                Int32(CRCL_RMW_DURABILITY_TRANSIENT_LOCAL), RclGraphEndpointRecord.rmwDurabilityTransientLocal)
        }
    }
#endif

#if SWIFT_ROS2_RCL && !SWIFT_ROS2_RCL_RMW_ZENOH && !os(Windows)
    /// `ROS2Context.graph()` against a real rcl + rmw_cyclonedds_cpp context.
    ///
    /// The first `graph()` call creates the graph node, and here it is the
    /// context's first node, so it is what makes rmw_cyclonedds_cpp create the
    /// CycloneDDS domain and start its threads, on the session's graph queue. The
    /// main thread's signal mask must survive that (#290).
    ///
    /// Domain 76 is used by no other test: rmw_cyclonedds_cpp creates a domain once
    /// per id and process, and a wire DDS session in the same process (the macOS CI
    /// toolchain runs every test target in one process) never deletes its domain.
    final class RclTopicGraphLiveTests: XCTestCase {
        func testListsOwnPublishersAndServersWithNode() throws {
            XCTAssertTrue(Thread.isMainThread)
            let mainBefore = Self.blockedSignals()

            let outcome = OutcomeBox()
            let context = ContextBox()
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                do {
                    outcome.set(.success(try await Self.runGraph(context: context)))
                } catch {
                    outcome.set(.failure(error))
                }
                done.signal()
            }
            guard done.wait(timeout: .now() + 60) == .success else {
                XCTFail("the graph run did not finish in time")
                // Do not leave the context running for the tests after this one.
                // The shutdown waits for a snapshot in flight, so bound it too.
                if let ctx = context.get() {
                    let shutDown = DispatchSemaphore(value: 0)
                    Task.detached {
                        await ctx.shutdown()
                        shutDown.signal()
                    }
                    _ = shutDown.wait(timeout: .now() + 10)
                }
                return
            }

            let whole = try XCTUnwrap(outcome.get()).get()
            let graph = whole.topics
            XCTAssertEqual(Self.blockedSignals(), mainBefore, "the main thread's signal mask changed")

            let latched = try XCTUnwrap(graph.first { $0.name == "/graph_live/latched" }, "\(graph)")
            XCTAssertEqual(latched.typeName, "std_msgs/msg/String")
            XCTAssertEqual(
                latched.publishers,
                [
                    EndpointQoS(
                        reliability: .reliable, durability: .transientLocal, nodeName: "graph_live",
                        nodeNamespace: "/graph_live", typeHash: StringMsg.typeInfo.typeHash)
                ])
            let imu = try XCTUnwrap(graph.first { $0.name == "/graph_live/imu" }, "\(graph)")
            XCTAssertEqual(imu.typeName, "sensor_msgs/msg/Imu")
            XCTAssertEqual(
                imu.publishers,
                [
                    EndpointQoS(
                        reliability: .bestEffort, durability: .volatile, nodeName: "graph_live",
                        nodeNamespace: "/graph_live", typeHash: Imu.typeInfo.typeHash)
                ])
            // The graph node itself publishes nothing and subscribes to nothing.
            let endpoints = graph.flatMap(\.publishers) + whole.subscribedTopics.flatMap(\.subscribers)
            XCTAssertFalse(endpoints.contains { $0.nodeName == "_swift_ros2_graph" }, "\(whole)")

            // The subscriptions: one to a topic of the same node, one to a topic nothing publishes.
            func subscribed(
                _ name: String, _ reliability: QoSProfile.Reliability, _ durability: QoSProfile.Durability
            ) -> SubscribedTopicInfo {
                SubscribedTopicInfo(
                    name: name, typeName: "std_msgs/msg/String",
                    subscribers: [
                        EndpointQoS(
                            reliability: reliability, durability: durability, nodeName: "graph_live",
                            nodeNamespace: "/graph_live", typeHash: StringMsg.typeInfo.typeHash)
                    ])
            }
            XCTAssertEqual(
                whole.subscribedTopics.filter { $0.name.hasPrefix("/graph_live/") },
                [
                    subscribed("/graph_live/command", .bestEffort, .volatile),
                    subscribed("/graph_live/latched", .reliable, .transientLocal),
                ])
            XCTAssertFalse(graph.contains { $0.name == "/graph_live/command" }, "\(graph)")

            // The service with a server, and not the one that has only a client.
            XCTAssertEqual(
                whole.services.filter { $0.typeName == TriggerSrv.typeInfo.serviceName },
                [
                    ServiceInfo(
                        name: "/graph_live/reset", typeName: TriggerSrv.typeInfo.serviceName,
                        servers: [.init(nodeName: "graph_live", nodeNamespace: "/graph_live")])
                ])
        }

        /// Opens the context, reads the graph before any node exists, then creates the
        /// publishers, the subscriptions and a server and polls until all are listed. Returns the last graph.
        /// Puts the context in `context` so a timed-out caller can shut it down.
        private static func runGraph(context: ContextBox) async throws -> ROS2Graph {
            let ctx = try await ROS2Context(transport: .rcl(domainId: 76))
            context.set(ctx)
            do {
                _ = try await ctx.graph()
                let node = try await ctx.createNode(name: "graph_live", namespace: "/graph_live")
                let latched = try await node.createPublisher(StringMsg.self, topic: "latched", qos: .latched)
                let imu = try await node.createPublisher(Imu.self, topic: "imu", qos: .sensorData)
                let server = try await node.createService(TriggerSrv.self, name: "reset") { _ in
                    TriggerSrv.Response(success: true, message: "")
                }
                let client = try await node.createClient(TriggerSrv.self, name: "elsewhere")
                let late = try await node.createSubscription(StringMsg.self, topic: "latched", qos: .latched)
                let command = try await node.createSubscription(StringMsg.self, topic: "command", qos: .sensorData)
                var graph = ROS2Graph(topics: [], subscribedTopics: [], services: [])
                let deadline = ContinuousClock.now + .seconds(15)
                while ContinuousClock.now < deadline {
                    graph = try await ctx.graph()
                    let names = Set(graph.topics.map(\.name) + graph.services.map(\.name))
                    if names.isSuperset(of: ["/graph_live/latched", "/graph_live/imu", "/graph_live/reset"]),
                        Set(graph.subscribedTopics.map(\.name)).isSuperset(
                            of: ["/graph_live/latched", "/graph_live/command"])
                    {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
                withExtendedLifetime((latched, imu, server, client, late, command)) {}
                await ctx.shutdown()
                do {
                    _ = try await ctx.graph()
                    throw TransportError.invalidConfiguration("graph() after shutdown did not throw")
                } catch TransportError.notConnected {
                }
                return graph
            } catch {
                await ctx.shutdown()
                throw error
            }
        }

        /// The signals blocked on the current thread.
        private static func blockedSignals() -> [Int32] {
            var mask = sigset_t()
            pthread_sigmask(SIG_BLOCK, nil, &mask)
            return (1..<32).filter { sigismember(&mask, $0) == 1 }
        }
    }

    private final class ContextBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: ROS2Context?

        func set(_ newValue: ROS2Context) {
            lock.lock()
            value = newValue
            lock.unlock()
        }

        func get() -> ROS2Context? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private final class OutcomeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<ROS2Graph, any Error>?

        func set(_ newValue: Result<ROS2Graph, any Error>) {
            lock.lock()
            value = newValue
            lock.unlock()
        }

        func get() -> Result<ROS2Graph, any Error>? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }
#endif
