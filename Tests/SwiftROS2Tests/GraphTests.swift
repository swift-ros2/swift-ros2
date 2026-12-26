import SwiftROS2
import SwiftROS2Transport
import XCTest

/// `ROS2Context.graph()`: the umbrella groups a session's subscriptions and its service
/// servers by name and type and sorts them, and lists the topics of the same snapshot as `topicGraph()` does.
final class GraphTests: XCTestCase {
    private func server(
        _ service: String, type: String = "std_srvs/srv/Trigger", node: String = "base", namespace: String = "/"
    ) -> GraphServiceServer {
        GraphServiceServer(serviceName: service, typeName: type, nodeName: node, nodeNamespace: namespace)
    }

    private func context(_ session: MockTransportSession) async throws -> ROS2Context {
        try await ROS2Context(transport: .zenoh(locator: "tcp/m:7447"), session: session)
    }

    func testGroupsServicesByNameAndTypeAndSorts() async throws {
        let session = MockTopicGraphSession()
        session.serviceServers = [
            server("/undock", node: "dock"),
            server("/dock", node: "z"),
            server("/dock", node: "a", namespace: "/b"),
            server("/dock", node: "b"),
            // A second server with the same node is kept.
            server("/dock", node: "b"),
            // One name with two types gives two entries.
            server("/dock", type: "std_srvs/srv/Empty", node: "old"),
            server("/base/get_parameters", type: "rcl_interfaces/srv/GetParameters"),
        ]
        let ctx = try await context(session)

        let services = try await ctx.graph().services

        XCTAssertEqual(
            services,
            [
                ServiceInfo(
                    name: "/base/get_parameters", typeName: "rcl_interfaces/srv/GetParameters",
                    servers: [.init(nodeName: "base", nodeNamespace: "/")]),
                ServiceInfo(
                    name: "/dock", typeName: "std_srvs/srv/Empty",
                    servers: [.init(nodeName: "old", nodeNamespace: "/")]),
                ServiceInfo(
                    name: "/dock", typeName: "std_srvs/srv/Trigger",
                    servers: [
                        .init(nodeName: "b", nodeNamespace: "/"),
                        .init(nodeName: "b", nodeNamespace: "/"),
                        .init(nodeName: "z", nodeNamespace: "/"),
                        .init(nodeName: "a", nodeNamespace: "/b"),
                    ]),
                ServiceInfo(
                    name: "/undock", typeName: "std_srvs/srv/Trigger",
                    servers: [.init(nodeName: "dock", nodeNamespace: "/")]),
            ])
        await ctx.shutdown()
    }

    /// Two versions of one type stay one entry, and each endpoint says which one it has.
    func testEveryEndpointKeepsItsTypeHash() async throws {
        func endpoint(_ topic: String, _ typeHash: String?) -> GraphTopicEndpoint {
            GraphTopicEndpoint(
                topicName: topic, typeName: "a_msgs/msg/State", reliability: .reliable, durability: .volatile,
                nodeName: "n", nodeNamespace: "/", typeHash: typeHash)
        }
        let session = MockTopicGraphSession()
        session.endpoints = [endpoint("/state", "RIHS01_2"), endpoint("/state", nil), endpoint("/state", "RIHS01_1")]
        session.subscriptions = [endpoint("/command", "RIHS01_3")]
        session.serviceServers = ["RIHS01_5", "RIHS01_4"].map {
            GraphServiceServer(
                serviceName: "/set", typeName: "a_msgs/srv/Set", nodeName: "n", nodeNamespace: "/", typeHash: $0)
        }
        let ctx = try await context(session)

        let graph = try await ctx.graph()

        XCTAssertEqual(graph.topics.map { $0.publishers.map(\.typeHash) }, [[nil, "RIHS01_1", "RIHS01_2"]])
        XCTAssertEqual(graph.subscribedTopics.map { $0.subscribers.map(\.typeHash) }, [["RIHS01_3"]])
        XCTAssertEqual(graph.services.map { $0.servers.map(\.typeHash) }, [["RIHS01_4", "RIHS01_5"]])
        await ctx.shutdown()
    }

    func testGroupsSubscriptionsByNameAndTypeAndSorts() async throws {
        func subscription(
            _ topic: String, type: String = "geometry_msgs/msg/PoseWithCovarianceStamped", node: String,
            reliability: TransportQoS.Reliability = .reliable, durability: TransportQoS.Durability = .volatile
        ) -> GraphTopicEndpoint {
            GraphTopicEndpoint(
                topicName: topic, typeName: type, reliability: reliability, durability: durability, nodeName: node,
                nodeNamespace: "/")
        }
        func subscriber(
            _ node: String, _ reliability: QoSProfile.Reliability = .reliable,
            _ durability: QoSProfile.Durability = .volatile
        ) -> EndpointQoS {
            EndpointQoS(reliability: reliability, durability: durability, nodeName: node, nodeNamespace: "/")
        }
        let session = MockTopicGraphSession()
        // Nothing publishes /initialpose, and nothing subscribes to /scan.
        session.endpoints = [
            GraphTopicEndpoint(
                topicName: "/scan", typeName: "sensor_msgs/msg/LaserScan", reliability: .bestEffort,
                durability: .volatile, nodeName: "lidar", nodeNamespace: "/")
        ]
        session.subscriptions = [
            subscription("/map", type: "nav_msgs/msg/OccupancyGrid", node: "rviz", durability: .transientLocal),
            subscription("/initialpose", node: "slam", reliability: .bestEffort),
            subscription("/initialpose", node: "amcl"),
            subscription("/initialpose", type: "geometry_msgs/msg/PoseStamped", node: "old"),
        ]
        let ctx = try await context(session)

        let graph = try await ctx.graph()

        XCTAssertEqual(graph.topics.map(\.name), ["/scan"])
        XCTAssertEqual(
            graph.subscribedTopics,
            [
                SubscribedTopicInfo(
                    name: "/initialpose", typeName: "geometry_msgs/msg/PoseStamped", subscribers: [subscriber("old")]),
                SubscribedTopicInfo(
                    name: "/initialpose", typeName: "geometry_msgs/msg/PoseWithCovarianceStamped",
                    subscribers: [subscriber("amcl"), subscriber("slam", .bestEffort)]),
                SubscribedTopicInfo(
                    name: "/map", typeName: "nav_msgs/msg/OccupancyGrid",
                    subscribers: [subscriber("rviz", .reliable, .transientLocal)]),
            ])
        await ctx.shutdown()
    }

    func testTopicsAreThoseOfTopicGraph() async throws {
        let session = MockTopicGraphSession()
        session.endpoints = [
            GraphTopicEndpoint(
                topicName: "/scan", typeName: "sensor_msgs/msg/LaserScan", reliability: .bestEffort,
                durability: .volatile, nodeName: "lidar", nodeNamespace: "/"),
            GraphTopicEndpoint(
                topicName: "/map", typeName: "nav_msgs/msg/OccupancyGrid", reliability: .reliable,
                durability: .transientLocal, nodeName: "map_server", nodeNamespace: "/"),
        ]
        let ctx = try await context(session)

        let graph = try await ctx.graph()
        let topics = try await ctx.topicGraph()

        XCTAssertEqual(graph.topics.map(\.name), ["/map", "/scan"])
        XCTAssertEqual(graph.topics, topics)
        XCTAssertEqual(graph.services, [])
        await ctx.shutdown()
    }

    func testSessionErrorsPassThrough() async throws {
        let session = MockTopicGraphSession()
        let ctx = try await context(session)
        for error in [TransportError.sessionUnhealthy("slow router"), .notConnected] {
            session.graphError = error
            do {
                _ = try await ctx.graph()
                XCTFail("expected \(error)")
            } catch let thrown as TransportError {
                XCTAssertEqual(thrown.errorDescription, error.errorDescription)
            }
        }
        await ctx.shutdown()
    }

    func testSessionWithoutGraphSupportThrowsUnsupportedFeature() async throws {
        let ctx = try await context(MockTransportSession())
        do {
            _ = try await ctx.graph()
            XCTFail("expected unsupportedFeature")
        } catch TransportError.unsupportedFeature(let feature) {
            XCTAssertEqual(feature, "graph")
        }
        await ctx.shutdown()
    }

    func testPublicInitializersAndEquality() {
        let service = ServiceInfo(
            name: "/dock", typeName: "std_srvs/srv/Trigger",
            servers: [ServiceInfo.Server(nodeName: "n", nodeNamespace: "/")])
        XCTAssertEqual(
            ROS2Graph(topics: [], subscribedTopics: [], services: [service]),
            ROS2Graph(topics: [], subscribedTopics: [], services: [service]))
        XCTAssertNotEqual(
            ROS2Graph(topics: [], subscribedTopics: [], services: [service]),
            ROS2Graph(topics: [], subscribedTopics: [], services: []))
        let subscribed = SubscribedTopicInfo(
            name: "/initialpose", typeName: "geometry_msgs/msg/PoseWithCovarianceStamped",
            subscribers: [
                EndpointQoS(reliability: .reliable, durability: .volatile, nodeName: "amcl", nodeNamespace: "/")
            ])
        XCTAssertNotEqual(
            ROS2Graph(topics: [], subscribedTopics: [subscribed], services: []),
            ROS2Graph(topics: [], subscribedTopics: [], services: []))
        XCTAssertNotEqual(service.servers[0], ServiceInfo.Server(nodeName: "n", nodeNamespace: "/a"))
    }
}
