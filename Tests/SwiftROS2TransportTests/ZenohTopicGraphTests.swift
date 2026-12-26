// ZenohTopicGraphTests.swift
// The wire Zenoh topic graph: the MP liveliness query, the session's own tokens, the
// deadline, single flight and the stalled-query budget.

import Foundation
import SwiftROS2TestSupport
import SwiftROS2Transport
import SwiftROS2Wire
import XCTest

final class ZenohTopicGraphTests: XCTestCase {
    private let remoteChatter =
        "@ros2_lv/0/aa11/0/10/MP/%/%/talker/%chatter/std_msgs::msg::dds_::String_/RIHS01_00/::,7:,:,:,,"
    private let remoteMap =
        "@ros2_lv/0/bb22/3/12/MP/%/%gt/map_server/%gt%map/nav_msgs::msg::dds_::OccupancyGrid_/:1:,1:,:,:,,"

    /// Short limits, so the stalled-query tests take about a second.
    private let shortLimits = ZenohGraphLimits(
        deadline: .milliseconds(150), abandonAfter: .milliseconds(500), stallCap: 3)

    private func openSession(
        _ client: MockZenohClient = MockZenohClient(), domainId: Int = 0
    ) async throws -> (ZenohTransportSession, MockZenohClient) {
        let session = ZenohTransportSession(client: client)
        try await session.open(
            config: .zenoh(locator: "tcp/127.0.0.1:7447", domainId: domainId, wireMode: .jazzy, connectionTimeout: 1))
        return (session, client)
    }

    private func publisher(
        _ session: ZenohTransportSession, topic: String = "/gt/chatter", qos: TransportQoS = .default
    ) throws -> any TransportPublisher {
        try session.createPublisher(
            topic: topic, typeName: "std_msgs/msg/String", typeHash: nil, qos: qos, nodeName: "pub_node",
            nodeNamespace: "/gt")
    }

    private func makeActionServer(_ session: ZenohTransportSession) throws -> any TransportActionServer {
        try session.createActionServer(
            name: "/fibonacci", actionTypeName: "example_interfaces/action/Fibonacci",
            roleTypeHashes: ActionRoleTypeHashes(
                sendGoalRequest: nil, sendGoalResponse: nil, cancelGoalRequest: nil, cancelGoalResponse: nil,
                getResultRequest: nil, getResultResponse: nil, feedbackMessage: nil, statusArray: nil),
            qos: .default,
            handlers: TransportActionServerHandlers(
                onSendGoal: { _, _ in (true, 0, 0) }, onCancelGoal: { _ in Data() },
                onGetResult: { _ in GetResultAck(status: 4, resultCDR: Data()) }))
    }

    private func ownChatter(_ qos: (TransportQoS.Reliability, TransportQoS.Durability) = (.reliable, .volatile))
        -> GraphTopicEndpoint
    {
        GraphTopicEndpoint(
            topicName: "/gt/chatter", typeName: "std_msgs/msg/String", reliability: qos.0, durability: qos.1,
            nodeName: "pub_node", nodeNamespace: "/gt")
    }

    /// Asserts that `body` throws `.sessionUnhealthy` and returns how long it took.
    @discardableResult
    private func assertSessionUnhealthy(
        file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void
    ) async -> Duration {
        let start = ContinuousClock.now
        do {
            try await body()
            XCTFail("expected sessionUnhealthy", file: file, line: line)
        } catch TransportError.sessionUnhealthy {
        } catch {
            XCTFail("expected sessionUnhealthy, got \(error)", file: file, line: line)
        }
        return ContinuousClock.now - start
    }

    // MARK: - Query and parsing

    func testQueriesTheMPTokensOfTheDomainAndParsesThem() async throws {
        let (session, client) = try await openSession(domainId: 7)
        defer { try? session.close() }
        client.remoteLivelinessTokens = [
            remoteChatter.replacingOccurrences(of: "@ros2_lv/0/", with: "@ros2_lv/7/"),
            remoteMap.replacingOccurrences(of: "@ros2_lv/0/", with: "@ros2_lv/7/"),
            // Not publishers, or not parseable: skipped.
            "@ros2_lv/7/cc/1/2/MS/%/%/n/%chatter/std_msgs::msg::dds_::String_/::,10:,:,:,,",
            "@ros2_lv/7/cc/1/2/MP/%/%/n/%chatter/std_msgs::msg::dds_::String_/garbage",
            // Another domain: not matched by the query.
            remoteChatter,
        ]

        let endpoints = try await session.publisherEndpoints()

        XCTAssertEqual(client.livelinessGets, ["@ros2_lv/7/*/*/*/MP/**"])
        XCTAssertEqual(
            Set(endpoints),
            [
                GraphTopicEndpoint(
                    topicName: "/chatter", typeName: "std_msgs/msg/String", reliability: .reliable,
                    durability: .volatile, nodeName: "talker", nodeNamespace: "/", typeHash: "RIHS01_00"),
                GraphTopicEndpoint(
                    topicName: "/gt/map", typeName: "nav_msgs/msg/OccupancyGrid", reliability: .reliable,
                    durability: .transientLocal, nodeName: "map_server", nodeNamespace: "/gt"),
            ])
        XCTAssertEqual(endpoints.count, 2)
    }

    func testThrowingGetMapsToSessionUnhealthy() async throws {
        let (session, client) = try await openSession()
        defer { try? session.close() }
        // The mock fires onFinish before it throws, as the C bridge does: the call must
        // still fail rather than return an empty graph.
        client.livelinessGetShouldThrow = .internalError("boom")
        await assertSessionUnhealthy { _ = try await session.publisherEndpoints() }
        client.livelinessGetShouldThrow = .sessionDisconnected("lost")
        await assertSessionUnhealthy { _ = try await session.publisherEndpoints() }
        XCTAssertTrue(session.isConnected)
    }

    func testNotConnectedWhenTheClientIsUnhealthyOrTheSessionClosed() async throws {
        let (session, client) = try await openSession()
        client.healthOverride = false
        do {
            _ = try await session.publisherEndpoints()
            XCTFail("expected notConnected")
        } catch TransportError.notConnected {}
        client.healthOverride = nil
        try session.close()
        do {
            _ = try await session.publisherEndpoints()
            XCTFail("expected notConnected")
        } catch TransportError.notConnected {}
        XCTAssertTrue(client.livelinessGets.isEmpty)
    }

    func testConcurrentCallsMakeOneQuery() async throws {
        let (session, client) = try await openSession()
        defer { try? session.close() }
        client.livelinessGetHolds = true

        async let first = session.publisherEndpoints()
        async let second = session.publisherEndpoints()
        await waitUntil { client.heldLivelinessQueries.count == 1 }
        // Give the second call time to arrive while the first query is in flight.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(client.livelinessGets.count, 1)

        let query = try XCTUnwrap(client.heldLivelinessQueries.first)
        query.reply(ZenohSample(keyExpr: remoteChatter, payload: Data(), attachment: nil))
        query.finish()
        let (a, b) = try await (first, second)
        XCTAssertEqual(a.map(\.topicName), ["/chatter"])
        XCTAssertEqual(b, a)
        XCTAssertEqual(client.livelinessGets.count, 1)
    }

    // MARK: - Own tokens

    func testOwnPublisherIsListedOnceWhetherOrNotTheRouterEchoesIt() async throws {
        for echoes in [true, false] {
            let client = MockZenohClient()
            client.livelinessEchoesOwnTokens = echoes
            let (session, _) = try await openSession(client)
            _ = try publisher(session)
            let endpoints = try await session.publisherEndpoints()
            XCTAssertEqual(endpoints, [ownChatter()], "echoes: \(echoes)")
            try session.close()
        }
    }

    func testClosedPublisherLeavesTheOwnTokenSet() async throws {
        let client = MockZenohClient()
        client.livelinessEchoesOwnTokens = false
        let (session, _) = try await openSession(client)
        defer { try? session.close() }
        let latched = try publisher(
            session, topic: "/gt/latched",
            qos: TransportQoS(reliability: .reliable, durability: .transientLocal, history: .keepLast(1)))
        let plain = try publisher(session)

        var endpoints = try await session.publisherEndpoints()
        XCTAssertEqual(endpoints.map(\.topicName).sorted(), ["/gt/chatter", "/gt/latched"])
        XCTAssertEqual(endpoints.first { $0.topicName == "/gt/latched" }?.durability, .transientLocal)

        try latched.close()
        endpoints = try await session.publisherEndpoints()
        XCTAssertEqual(endpoints, [ownChatter()])

        try plain.close()
        endpoints = try await session.publisherEndpoints()
        XCTAssertEqual(endpoints, [])
        // The token itself was undeclared too.
        XCTAssertEqual(client.livelinessHandles.map(\.closeCount), [1, 1])
    }

    func testClosedActionServerTokensLeaveTheOwnTokenSet() async throws {
        let client = MockZenohClient()
        client.livelinessEchoesOwnTokens = false
        let (session, _) = try await openSession(client)
        defer { try? session.close() }
        let server = try makeActionServer(session)

        let endpoints = try await session.publisherEndpoints()
        XCTAssertEqual(
            endpoints.sorted { $0.topicName < $1.topicName }.map { "\($0.topicName) \($0.typeName) \($0.durability)" },
            [
                "/fibonacci/_action/feedback example_interfaces/action/Fibonacci_FeedbackMessage volatile",
                "/fibonacci/_action/status action_msgs/msg/GoalStatusArray transientLocal",
            ])

        try server.close()
        let after = try await session.publisherEndpoints()
        XCTAssertEqual(after, [])
    }

    /// Remote nodes do not see a publisher whose token failed, so neither does the graph.
    func testPublisherWhoseDeclarationFailedIsNotListed() async throws {
        let client = MockZenohClient()
        client.livelinessEchoesOwnTokens = false
        let (session, _) = try await openSession(client)
        defer { try? session.close() }
        client.declareLivelinessTokenShouldThrow = .internalError("boom")
        _ = try publisher(session)
        let endpoints = try await session.publisherEndpoints()
        XCTAssertEqual(endpoints, [])
    }

    func testOwnTokenSetIsEmptyAfterClose() async throws {
        let client = MockZenohClient()
        client.livelinessEchoesOwnTokens = false
        let (session, _) = try await openSession(client)
        _ = try publisher(session)
        try session.close()
        try await session.open(config: .zenoh(locator: "tcp/127.0.0.1:7447", domainId: 0, connectionTimeout: 1))
        defer { try? session.close() }
        let endpoints = try await session.publisherEndpoints()
        XCTAssertEqual(endpoints, [])
    }

    /// A publisher token declared while the session closes is not listed after a reopen.
    func testTokenDeclaredWhileClosingIsNotListedAfterReopen() async throws {
        let client = MockZenohClient()
        client.livelinessEchoesOwnTokens = false
        let (session, _) = try await openSession(client)
        // close() runs between the declaration and the token joining the own-token set.
        client.onDeclareLivelinessToken = { keyExpr in
            guard keyExpr.contains("/MP/") else { return }
            client.onDeclareLivelinessToken = nil
            try? session.close()
        }
        _ = try? publisher(session)
        XCTAssertNil(client.onDeclareLivelinessToken, "the publisher token was never declared")

        try await session.open(config: .zenoh(locator: "tcp/127.0.0.1:7447", domainId: 0, connectionTimeout: 1))
        defer { try? session.close() }
        let endpoints = try await session.publisherEndpoints()
        XCTAssertEqual(endpoints, [])
    }

    // MARK: - The whole graph

    private let remoteDock =
        "@ros2_lv/0/bb22/3/20/SS/%/%gt/base/%gt%dock/std_srvs::srv::dds_::Trigger_/RIHS01_00/::,10:,:,:,,"

    func testGraphSnapshotReadsEveryListWithOneQueryOnTheDomain() async throws {
        let (session, client) = try await openSession(domainId: 7)
        defer { try? session.close() }
        client.remoteLivelinessTokens =
            [
                remoteChatter, remoteDock,
                "@ros2_lv/0/bb22/3/3/NN/%/%gt/base",
                "@ros2_lv/0/cc/1/2/MS/%/%/n/%cmd/std_msgs::msg::dds_::String_/RIHS01_11/2:1:,10:,:,:,,/backends:cpu:",
                "@ros2_lv/0/cc/1/3/SC/%/%/n/%gt%undock/std_srvs::srv::dds_::Trigger_/::,10:,:,:,,",
                "@ros2_lv/0/cc/1/4/SS/%/%/n/%broken/std_srvs::srv::dds_::Trigger_/garbage",
            ].map { $0.replacingOccurrences(of: "@ros2_lv/0/", with: "@ros2_lv/7/") } + [remoteMap]

        let graph = try await session.graphSnapshot()

        XCTAssertEqual(client.livelinessGets, ["@ros2_lv/7/**"])
        XCTAssertEqual(graph.publishers.map(\.topicName), ["/chatter"])
        XCTAssertEqual(
            graph.subscriptions,
            [
                GraphTopicEndpoint(
                    topicName: "/cmd", typeName: "std_msgs/msg/String", reliability: .bestEffort,
                    durability: .transientLocal, nodeName: "n", nodeNamespace: "/", typeHash: "RIHS01_11")
            ])
        // Neither the client of /gt/undock nor the token that does not parse.
        XCTAssertEqual(
            graph.serviceServers,
            [
                GraphServiceServer(
                    serviceName: "/gt/dock", typeName: "std_srvs/srv/Trigger", nodeName: "base", nodeNamespace: "/gt",
                    typeHash: "RIHS01_00")
            ])
        let publishers = try await session.publisherEndpoints()
        XCTAssertEqual(publishers, graph.publishers)
    }

    /// A service server of this session, and an action server's three services, are listed
    /// whether or not the router echoes their tokens, and leave with them.
    func testOwnServiceServersAreListedUntilTheyClose() async throws {
        for echoes in [true, false] {
            let client = MockZenohClient()
            client.livelinessEchoesOwnTokens = echoes
            let (session, _) = try await openSession(client)
            defer { try? session.close() }
            let service = try session.createServiceServer(
                name: "/gt/reset", serviceTypeName: "std_srvs/srv/Trigger", requestTypeHash: nil,
                responseTypeHash: nil, serviceTypeHash: nil, qos: .default, nodeName: "base", nodeNamespace: "/gt",
                handler: { _ in Data() })
            let action = try makeActionServer(session)

            var graph = try await session.graphSnapshot()
            XCTAssertEqual(
                Set(graph.serviceServers.map { "\($0.serviceName) \($0.typeName)" }),
                [
                    "/gt/reset std_srvs/srv/Trigger",
                    "/fibonacci/_action/send_goal example_interfaces/action/Fibonacci_SendGoal",
                    "/fibonacci/_action/cancel_goal action_msgs/srv/CancelGoal",
                    "/fibonacci/_action/get_result example_interfaces/action/Fibonacci_GetResult",
                ], "echoes: \(echoes)")
            XCTAssertEqual(graph.serviceServers.count, 4)
            XCTAssertEqual(graph.serviceServers.first { $0.serviceName == "/gt/reset" }?.nodeName, "base")
            XCTAssertEqual(graph.serviceServers.first { $0.serviceName == "/gt/reset" }?.nodeNamespace, "/gt")
            // The servers' tokens do not reach the topic graph.
            let publishers = try await session.publisherEndpoints()
            XCTAssertEqual(
                Set(publishers.map(\.topicName)), ["/fibonacci/_action/feedback", "/fibonacci/_action/status"])

            try service.close()
            try action.close()
            graph = try await session.graphSnapshot()
            XCTAssertEqual(graph, GraphSnapshot(), "echoes: \(echoes)")
        }
    }

    /// As the servers: a subscription, and an action client's two.
    func testOwnSubscriptionsAreListedUntilTheyClose() async throws {
        for echoes in [true, false] {
            let client = MockZenohClient()
            client.livelinessEchoesOwnTokens = echoes
            let (session, _) = try await openSession(client)
            defer { try? session.close() }
            let subscription = try session.createSubscriber(
                topic: "/gt/chatter", typeName: "std_msgs/msg/String", typeHash: nil, qos: .default,
                nodeName: "pub_node", nodeNamespace: "/gt", handler: { _, _ in })
            let action = try session.createActionClient(
                name: "/fibonacci", actionTypeName: "example_interfaces/action/Fibonacci",
                roleTypeHashes: ActionRoleTypeHashes(
                    sendGoalRequest: nil, sendGoalResponse: nil, cancelGoalRequest: nil, cancelGoalResponse: nil,
                    getResultRequest: nil, getResultResponse: nil, feedbackMessage: nil, statusArray: nil),
                qos: .default)

            var graph = try await session.graphSnapshot()
            XCTAssertEqual(
                Set(graph.subscriptions.map(\.topicName)),
                ["/gt/chatter", "/fibonacci/_action/feedback", "/fibonacci/_action/status"], "echoes: \(echoes)")
            XCTAssertEqual(graph.subscriptions.count, 3)
            XCTAssertTrue(graph.subscriptions.contains(ownChatter()))
            // Neither the subscriptions nor the client's services reach the other lists.
            XCTAssertEqual(graph.publishers, [])
            XCTAssertEqual(graph.serviceServers, [])

            try subscription.close()
            try action.close()
            graph = try await session.graphSnapshot()
            XCTAssertEqual(graph, GraphSnapshot(), "echoes: \(echoes)")
        }
    }

    /// The two graph calls ask on different keys: neither joins the other's query, and each
    /// has its own answer.
    func testGraphSnapshotDoesNotJoinAQueryForThePublishers() async throws {
        let (session, client) = try await openSession()
        defer { try? session.close() }
        client.livelinessGetHolds = true

        async let publishers = session.publisherEndpoints()
        await waitUntil { client.heldLivelinessQueries.count == 1 }
        async let graph = session.graphSnapshot()
        await waitUntil { client.heldLivelinessQueries.count == 2 }
        XCTAssertEqual(client.livelinessGets, ["@ros2_lv/0/*/*/*/MP/**", "@ros2_lv/0/**"])

        for token in [remoteChatter, remoteDock] {
            client.heldLivelinessQueries[1].reply(ZenohSample(keyExpr: token, payload: Data(), attachment: nil))
        }
        for query in client.heldLivelinessQueries { query.finish() }
        let (none, whole) = try await (publishers, graph)
        XCTAssertEqual(none, [])
        XCTAssertEqual(whole.publishers.map(\.topicName), ["/chatter"])
        XCTAssertEqual(whole.serviceServers.map(\.serviceName), ["/gt/dock"])
    }

    /// Either call can stall the session, `isConnected` reports it whichever did, the other
    /// call goes on, and close() resets both.
    func testEachQueryObjectCountsForTheSessionsHealthAndIsReset() async throws {
        let calls: [(String, @Sendable (ZenohTransportSession) async throws -> Void)] = [
            ("publisherEndpoints", { _ = try await $0.publisherEndpoints() }),
            ("graphSnapshot", { _ = try await $0.graphSnapshot() }),
        ]
        for (index, (name, call)) in calls.enumerated() {
            let (session, client) = try await openSession()
            session.graphLimits = ZenohGraphLimits(
                deadline: .milliseconds(50), abandonAfter: .milliseconds(100), stallCap: 1)
            client.livelinessGetHolds = true
            await assertSessionUnhealthy { try await call(session) }
            XCTAssertTrue(session.isConnected, name)
            try await Task.sleep(for: .milliseconds(150))
            await assertSessionUnhealthy { try await call(session) }
            XCTAssertFalse(session.isConnected, name)

            client.livelinessGetHolds = false
            do {
                try await calls[1 - index].1(session)
            } catch {
                XCTFail("\(name) stalled the other call: \(error)")
            }

            try session.close()
            try await session.open(config: .zenoh(locator: "tcp/127.0.0.1:7447", domainId: 0, connectionTimeout: 1))
            XCTAssertTrue(session.isConnected, name)
            try await call(session)
            try session.close()
        }
    }

    // MARK: - Deadline, single flight, stalled budget

    func testUnansweredQueryThrowsAtTheDeadlineAndALateFinalIsHarmless() async throws {
        let (session, client) = try await openSession()
        defer { try? session.close() }
        session.graphLimits = shortLimits
        client.livelinessGetHolds = true

        let elapsed = await assertSessionUnhealthy { _ = try await session.publisherEndpoints() }
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(150))
        XCTAssertLessThan(elapsed, .seconds(1))

        // A reply and the final after the deadline: no second resume, nothing returned.
        let query = try XCTUnwrap(client.heldLivelinessQueries.first)
        query.reply(ZenohSample(keyExpr: remoteChatter, payload: Data(), attachment: nil))
        query.finish()
        query.finish()

        // The query has its final, so the next call starts a new one.
        client.livelinessGetHolds = false
        client.remoteLivelinessTokens = [remoteChatter]
        let endpoints = try await session.publisherEndpoints()
        XCTAssertEqual(endpoints.map(\.topicName), ["/chatter"])
        XCTAssertEqual(client.livelinessGets.count, 2)
    }

    func testCallWhileATimedOutQueryIsPendingThrowsAtOnceThenANewQueryStartsAfterTheAbandonTime() async throws {
        let (session, client) = try await openSession()
        defer { try? session.close() }
        session.graphLimits = shortLimits
        client.livelinessGetHolds = true

        await assertSessionUnhealthy { _ = try await session.publisherEndpoints() }
        // The query started before the first call returned, so `abandonAfter` after that
        // return it is old enough to abandon, however slow the runner is.
        let firstReturned = ContinuousClock.now

        let atOnce = await assertSessionUnhealthy { _ = try await session.publisherEndpoints() }
        XCTAssertLessThan(atOnce, .milliseconds(100))
        XCTAssertEqual(client.livelinessGets.count, 1)

        try await Task.sleep(until: firstReturned + shortLimits.abandonAfter, clock: .continuous)
        client.livelinessGetHolds = false
        client.remoteLivelinessTokens = [remoteChatter]
        let endpoints = try await session.publisherEndpoints()
        XCTAssertEqual(endpoints.map(\.topicName), ["/chatter"])
        XCTAssertEqual(client.livelinessGets.count, 2)
        XCTAssertTrue(session.isConnected)
    }

    func testLateFinalOfAnAbandonedQueryLowersTheCount() async throws {
        let (session, client) = try await openSession()
        defer { try? session.close() }
        session.graphLimits = ZenohGraphLimits(
            deadline: .milliseconds(150), abandonAfter: .milliseconds(400), stallCap: 2)
        client.livelinessGetHolds = true

        // q1 times out and is abandoned by the call that starts q2.
        await assertSessionUnhealthy { _ = try await session.publisherEndpoints() }
        try await Task.sleep(for: .milliseconds(450))
        await assertSessionUnhealthy { _ = try await session.publisherEndpoints() }
        XCTAssertEqual(client.livelinessGets.count, 2)

        // q1's final arrives: one abandoned query fewer.
        client.heldLivelinessQueries[0].finish()

        // Abandoning q2 now leaves one abandoned query, below the cap of 2: q3 starts.
        try await Task.sleep(for: .milliseconds(450))
        await assertSessionUnhealthy { _ = try await session.publisherEndpoints() }
        XCTAssertEqual(client.livelinessGets.count, 3)
        XCTAssertTrue(session.isConnected)
    }

    func testThirdAbandonedQueryMarksTheSessionGraphStalled() async throws {
        let (session, client) = try await openSession()
        session.graphLimits = shortLimits
        let pub = try publisher(session)
        client.livelinessGetHolds = true

        // q1, q2 and q3 each time out; each later call abandons the one before.
        for expectedGets in 1...3 {
            await assertSessionUnhealthy { _ = try await session.publisherEndpoints() }
            XCTAssertEqual(client.livelinessGets.count, expectedGets)
            XCTAssertTrue(session.isConnected)
            try await Task.sleep(for: .milliseconds(550))
        }

        // Abandoning q3 reaches the cap: the call throws at once and starts nothing.
        let atOnce = await assertSessionUnhealthy { _ = try await session.publisherEndpoints() }
        XCTAssertLessThan(atOnce, .milliseconds(100))
        XCTAssertEqual(client.livelinessGets.count, 3)
        XCTAssertFalse(session.isConnected)

        // Sticky: later calls throw at once, and late finals do not clear the mark.
        await assertSessionUnhealthy { _ = try await session.publisherEndpoints() }
        for query in client.heldLivelinessQueries { query.finish() }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(session.isConnected)
        await assertSessionUnhealthy { _ = try await session.publisherEndpoints() }
        XCTAssertEqual(client.livelinessGets.count, 3)

        // Publishing and creating entities keep working on a graph-stalled session.
        try pub.publish(data: Data([0, 1, 0, 0]), timestamp: 1, sequenceNumber: 1)
        XCTAssertEqual(client.puts.count, 1)
        XCTAssertNoThrow(try publisher(session, topic: "/gt/other"))

        // close() resets the mark.
        try session.close()
        try await session.open(config: .zenoh(locator: "tcp/127.0.0.1:7447", domainId: 0, connectionTimeout: 1))
        defer { try? session.close() }
        XCTAssertTrue(session.isConnected)
        client.livelinessGetHolds = false
        let endpoints = try await session.publisherEndpoints()
        XCTAssertEqual(endpoints, [])
    }

    /// Closing the session fails a call that is waiting with `.notConnected`.
    func testCloseFailsAWaitingCall() async throws {
        let (session, client) = try await openSession()
        client.livelinessGetHolds = true
        async let call = session.publisherEndpoints()
        await waitUntil { client.heldLivelinessQueries.count == 1 }
        try session.close()
        do {
            _ = try await call
            XCTFail("expected notConnected")
        } catch TransportError.notConnected {}
    }
}
