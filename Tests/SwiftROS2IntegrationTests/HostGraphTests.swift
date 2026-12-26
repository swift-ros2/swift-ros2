import Foundation
import SwiftROS2
import SwiftROS2TestSupport
import XCTest

#if !os(Windows)  // no `kill` there, and the script needs bash
    /// `ROS2Context.graph()` beside real ROS 2 nodes: what it lists must be what the `ros2`
    /// command line of the same host says of those nodes.
    ///
    /// Requires the environment `Scripts/host-graph/check.sh` sets up, which starts the nodes of
    /// `Scripts/graph-tokens/graph_node.py` and writes the command line's report. Skips otherwise.
    /// It ends the nodes, so `HostSubscriptionTests` run before it:
    ///
    ///     Scripts/host-graph/check.sh rmw_zenoh_cpp swift test --filter HostGraphTests
    ///     Scripts/host-graph/check.sh rmw_cyclonedds_cpp swift test --filter HostGraphTests
    ///
    /// On Linux RCL builds `.dds` resolves to rcl, so the second line tests that backend there.
    final class HostGraphTests: XCTestCase {
        /// The JSON of `Scripts/host-graph/report.py`.
        private struct Report: Decodable {
            struct Endpoint: Decodable {
                let topic: String
                let type: String
                let hash: String?
                let node: String
                let reliable: Bool
                let transientLocal: Bool

                var line: String {
                    "\(topic) \(type) \(hash ?? "no hash") \(node) reliable:\(reliable) transientLocal:\(transientLocal)"
                }
            }
            struct Server: Decodable {
                let name: String
                let type: String
                let hash: String
                let node: String
            }
            struct Listed: Decodable {
                let name: String
                let type: String
            }
            struct Action: Decodable {
                let name: String
                let type: String
                let servers: [String]
                let clients: [String]
            }
            let nodes: [String]
            let topics: [Endpoint]
            let subscribedTopics: [Endpoint]
            let services: [Server]
            let listedServices: [Listed]
            let actions: [Action]
        }

        /// One test, because it ends by ending the nodes.
        func testTheGraphIsWhatTheCommandLineSays() async throws {
            let environment = ProcessInfo.processInfo.environment
            guard let path = environment["ROS2_HOST_REPORT"], !path.isEmpty else {
                throw XCTSkip("Run through Scripts/host-graph/check.sh, which starts ROS 2 nodes to compare with")
            }
            let report = try JSONDecoder().decode(Report.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
            let domainId = try XCTUnwrap(environment["ROS2_HOST_DOMAIN_ID"].flatMap(Int.init))
            let locator = environment["ROS2_HOST_LOCATOR"] ?? ""
            let transport: TransportConfig =
                locator.isEmpty ? .ddsMulticast(domainId: domainId) : .zenoh(locator: locator, domainId: domainId)
            let context = try await ROS2Context(transport: transport, distro: .jazzy)

            let topics = report.topics.map(\.line).sorted()
            let subscribedTopics = report.subscribedTopics.map(\.line).sorted()
            let announced = Self.serviceHashesAreAnnounced(in: environment)
            let servers = report.services
                .map { "\($0.name) \($0.type) \(announced ? $0.hash : "no hash") \($0.node)" }.sorted()
            XCTAssertGreaterThan(servers.count, 0)
            // Nothing publishes it: only its subscription puts it in the graph.
            XCTAssertFalse(report.topics.contains { $0.topic == "/initialpose" })
            XCTAssertEqual(report.subscribedTopics.filter { $0.topic == "/initialpose" }.count, 1)

            // Discovery takes a moment on DDS: poll until all lists agree, then say what differs.
            var graph = ROS2Graph(topics: [], subscribedTopics: [], services: [])
            await eventually(timeout: 15, interval: .milliseconds(200)) {
                graph = (try? await context.graph()) ?? graph
                return Self.topics(of: graph, ownedBy: report.nodes) == topics
                    && Self.subscribedTopics(of: graph, ownedBy: report.nodes) == subscribedTopics
                    && Self.servers(of: graph, ownedBy: report.nodes) == servers
            }
            XCTAssertEqual(Self.topics(of: graph, ownedBy: report.nodes), topics)
            XCTAssertEqual(Self.subscribedTopics(of: graph, ownedBy: report.nodes), subscribedTopics)
            XCTAssertEqual(Self.servers(of: graph, ownedBy: report.nodes), servers)

            // `ros2 service list` has two names more: the ones only a client asks for.
            let served = Set(graph.services.map { "\($0.name) \($0.typeName)" })
            let clientsOnly = report.listedServices.filter { !served.contains("\($0.name) \($0.type)") }.map(\.name)
            XCTAssertEqual(
                Set(clientsOnly),
                [
                    "/gt34/clear", "/gt34/other_lookup/_action/send_goal", "/gt34/other_lookup/_action/get_result",
                    "/gt34/other_lookup/_action/cancel_goal",
                ])

            // rcl_action reads the servers of an action from the publishers of its feedback and the
            // clients from the subscriptions to it, so the graph already tells both: `ros2 action
            // info` names the same nodes.
            func reported(_ role: KeyPath<Report.Action, [String]>) -> [String] {
                report.actions.flatMap { action in
                    action[keyPath: role].map { "\(action.name) \(action.type) \($0)" }
                }.sorted()
            }
            XCTAssertEqual(
                Self.actionNodes(graph.topics.map { ($0.name, $0.typeName, $0.publishers) }), reported(\.servers))
            XCTAssertEqual(
                Self.actionNodes(graph.subscribedTopics.map { ($0.name, $0.typeName, $0.subscribers) }),
                reported(\.clients))
            XCTAssertFalse(reported(\.clients).isEmpty)

            // The nodes end, and what they had leaves the graph.
            let node = try XCTUnwrap(environment["ROS2_HOST_NODE_PID"].flatMap(Int32.init))
            XCTAssertEqual(kill(node, SIGINT), 0)
            await waitUntil("the ended nodes' endpoints leave the graph", interval: .milliseconds(200)) {
                graph = (try? await context.graph()) ?? graph
                return Self.topics(of: graph, ownedBy: report.nodes).isEmpty
                    && Self.subscribedTopics(of: graph, ownedBy: report.nodes).isEmpty
                    && Self.servers(of: graph, ownedBy: report.nodes).isEmpty
            }
            await context.shutdown()
        }

        /// Whether the graph can say the hash of a service's type: over Zenoh always, over DDS
        /// when the nodes' distribution announces it, and not through rcl.
        private static func serviceHashesAreAnnounced(in environment: [String: String]) -> Bool {
            if environment["ROS2_HOST_LOCATOR"]?.isEmpty == false { return true }
            #if SWIFT_ROS2_RCL
                return false
            #else
                return !["humble", "jazzy", "kilted"].contains(environment["ROS2_HOST_DISTRO"] ?? "")
            #endif
        }

        private static func fullName(_ namespace: String, _ name: String) -> String {
            namespace == "/" ? "/\(name)" : "\(namespace)/\(name)"
        }

        /// The command line's own nodes are in the graph too while it runs.
        private static func topics(of graph: ROS2Graph, ownedBy nodes: [String]) -> [String] {
            graph.topics.flatMap { lines($0.name, $0.typeName, $0.publishers, ownedBy: nodes) }.sorted()
        }

        /// One line per subscription of `nodes`.
        private static func subscribedTopics(of graph: ROS2Graph, ownedBy nodes: [String]) -> [String] {
            graph.subscribedTopics.flatMap { lines($0.name, $0.typeName, $0.subscribers, ownedBy: nodes) }.sorted()
        }

        private static func lines(
            _ topic: String, _ type: String, _ endpoints: [EndpointQoS], ownedBy nodes: [String]
        ) -> [String] {
            endpoints.map {
                Report.Endpoint(
                    topic: topic, type: type, hash: $0.typeHash, node: fullName($0.nodeNamespace, $0.nodeName),
                    reliable: $0.reliability == .reliable, transientLocal: $0.durability == .transientLocal)
            }.filter { nodes.contains($0.node) }.map(\.line)
        }

        /// "action type node" for every node with an endpoint on an action's feedback.
        private static func actionNodes(_ topics: [(name: String, type: String, endpoints: [EndpointQoS])]) -> [String]
        {
            let suffix = "/_action/feedback"
            let typeSuffix = "_FeedbackMessage"
            return topics.filter { $0.name.hasSuffix(suffix) && $0.type.hasSuffix(typeSuffix) }.flatMap { topic in
                topic.endpoints.map {
                    "\(topic.name.dropLast(suffix.count)) \(topic.type.dropLast(typeSuffix.count)) "
                        + fullName($0.nodeNamespace, $0.nodeName)
                }
            }.sorted()
        }

        private static func servers(of graph: ROS2Graph, ownedBy nodes: [String]) -> [String] {
            graph.services.flatMap { service in
                service.servers.map { ($0.typeHash ?? "no hash", fullName($0.nodeNamespace, $0.nodeName)) }
                    .filter { nodes.contains($0.1) }.map { "\(service.name) \(service.typeName) \($0.0) \($0.1)" }
            }.sorted()
        }
    }
#endif
