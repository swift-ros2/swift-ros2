import Foundation
import SwiftROS2
import SwiftROS2Dynamic
import SwiftROS2ExampleInterfaces
import SwiftROS2TestFixtures
import SwiftROS2TestSupport
import TypeDescriptionInterfaces
import XCTest

#if !os(Windows)  // the script needs bash
    /// Services and an action of the real ROS 2 node of `Scripts/host-graph/service_node.py`,
    /// on whatever RMW the node runs. Skips without its environment:
    ///
    ///     ROS2_HOST_SERVICES=1 Scripts/host-graph/check.sh rmw_fastrtps_cpp swift test --filter HostServiceTests
    ///
    /// With a DDS RMW these are the two request mappings of DDS: the header of
    /// rmw_cyclonedds_cpp and the sample identity of rmw_fastrtps_cpp, which a client reads
    /// from the server it is matched with.
    final class HostServiceTests: XCTestCase {
        /// The services of the node in the JSON of `Scripts/host-graph/report.py`.
        private struct Report: Decodable {
            struct Endpoint: Decodable, Hashable { let type, hash, node: String }
            let services: [Endpoint]
        }

        private static let nodeName = "/hs/service_node"

        private var host: Host!
        private var context: ROS2Context!
        private var node: ROS2Node!

        override func setUp() async throws {
            host = try Host()
            try XCTSkipUnless(host.environment["ROS2_HOST_SERVICES"] == "1", "Run check.sh with ROS2_HOST_SERVICES=1")
            context = try await host.makeContext()
            node = try await context.createNode(name: "caller", namespace: "/tools")
        }

        override func tearDown() async throws {
            await context?.shutdown()
        }

        /// A client of a service of the node, by the type the node itself describes.
        private func describedClient(
            _ name: String, _ typeName: String
        ) async throws -> (client: ROS2RawClient, type: DynamicServiceType) {
            let path = try XCTUnwrap(host.environment["ROS2_HOST_REPORT"])
            let report = try JSONDecoder().decode(Report.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
            let service = try XCTUnwrap(report.services.first { $0.type == typeName && $0.node == Self.nodeName })
            let answer = try await node.typeDescription(
                of: typeName, typeHash: service.hash, fromNode: "service_node", namespace: "/hs", timeout: .seconds(10))
            let type = try DynamicServiceType(answer.typeDescription, sources: answer.typeSources)
            let client = try await node.createRawClient(name: name, typeName: typeName, typeHash: service.hash)
            try await client.waitForService(timeout: .seconds(10))
            return (client, type)
        }

        private func adder(on node: ROS2Node? = nil) async throws -> ROS2Client<AddTwoIntsSrv> {
            let client = try await (node ?? self.node).createClient(AddTwoIntsSrv.self, name: "/hs/add")
            try await client.waitForService(timeout: .seconds(10))
            return client
        }

        /// The sums of `count` calls, by the first number of each: `atOnce` calls at a time,
        /// which stays within the 10 samples a service's default QoS keeps (more at once and
        /// the request writer drops the oldest before the server has them).
        private func sums(
            of client: ROS2Client<AddTwoIntsSrv>, first: Int64, count: Int64, atOnce: Int64 = 8
        ) async throws -> [Int64: Int64] {
            var sums: [Int64: Int64] = [:]
            for start in stride(from: first, to: first + count, by: Int(atOnce)) {
                try await withThrowingTaskGroup(of: (Int64, Int64).self) { group in
                    for a in start..<min(start + atOnce, first + count) {
                        group.addTask {
                            (a, try await client.call(.init(a: a, b: a * 1000), timeout: .seconds(30)).sum)
                        }
                    }
                    for try await (a, sum) in group { sums[a] = sum }
                }
            }
            return sums
        }

        /// The node answers the calls of a burst in another order than they were made, and
        /// every call gets the answer to its own request.
        func testCallsAtOnceGetTheirOwnAnswers() async throws {
            let client = try await adder()
            let sums = try await sums(of: client, first: 1, count: 200)
            XCTAssertEqual(sums.count, 200)
            for (a, sum) in sums { XCTAssertEqual(sum, a * 1001) }
            // And one after the other, behind the burst.
            for a in Int64(300)..<320 {
                let sum = try await client.call(.init(a: a, b: 1), timeout: .seconds(10)).sum
                XCTAssertEqual(sum, a + 1)
            }
        }

        /// Two clients of one service see each other's replies on the reply topic, and each
        /// takes only its own.
        func testTwoClientsOfOneService() async throws {
            let other = try await context.createNode(name: "second_caller", namespace: "/tools")
            let first = try await adder()
            let second = try await adder(on: other)
            async let firstSums = sums(of: first, first: 1, count: 60, atOnce: 4)
            async let secondSums = sums(of: second, first: 1000, count: 60, atOnce: 4)
            let (a, b) = try await (firstSums, secondSums)
            XCTAssertEqual(a.count, 60)
            XCTAssertEqual(b.count, 60)
            for (number, sum) in a { XCTAssertEqual(sum, number * 1001) }
            for (number, sum) in b { XCTAssertEqual(sum, number * 1001) }
        }

        /// The reply to a call that gave up does not answer a later call.
        func testAReplyAfterItsCallTimedOut() async throws {
            let client = try await adder()
            do {
                // The node answers this one after 1.5 s.
                _ = try await client.call(.init(a: 1, b: -1), timeout: .milliseconds(300))
                XCTFail("answered within 300 ms")
            } catch ServiceError.timeout {
            } catch ServiceError.handlerFailed(let reason) where !(host.environment["ROS2_HOST_LOCATOR"] ?? "").isEmpty
            {
                // Over Zenoh the query itself ends, and the client passes its word on.
                XCTAssertEqual(reason, "Timeout")
            }
            let sum = try await client.call(.init(a: 2, b: 5), timeout: .seconds(10)).sum
            XCTAssertEqual(sum, 7)
            // The late reply arrives while nothing waits for it.
            try await Task.sleep(for: .seconds(2))
            let next = try await client.call(.init(a: 3, b: 5), timeout: .seconds(10)).sum
            XCTAssertEqual(next, 8)
        }

        /// A client's first call, made the moment the service is there and answered at once.
        /// The server must have the client's reply reader by then, or its answer goes nowhere:
        /// a server on rmw_fastrtps_cpp does not wait for a reader of ours, so a client makes
        /// its reply reader before its request writer. Half of the calls ask the node with
        /// the most endpoints for a type, which is where an answer was lost before that.
        func testTheFirstCallOfANewClient() async throws {
            let count = Int64(host.environment["ROS2_HOST_FIRST_CALLS"] ?? "") ?? 100
            // No node of Humble describes a type.
            let described: Report.Endpoint? =
                try host.distro == .humble
                ? nil
                : {
                    let path = try XCTUnwrap(host.environment["ROS2_HOST_REPORT"])
                    let report = try JSONDecoder().decode(
                        Report.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
                    return try XCTUnwrap(report.services.first { $0.node == "/gt34/graph_node" })
                }()
            var lost: [Int64] = []
            for round in 0..<count {
                do {
                    if let described, round % 2 == 1 {
                        let answer = try await node.typeDescription(
                            of: described.type, typeHash: described.hash, fromNode: "graph_node", namespace: "/gt34",
                            timeout: .seconds(3))
                        XCTAssertTrue(answer.successful)
                    } else {
                        let client = try await adder()
                        defer { client.cancel() }
                        // A multiple of 7: the node does not wait before it answers.
                        let sum = try await client.call(.init(a: 7, b: round), timeout: .seconds(3)).sum
                        XCTAssertEqual(sum, 7 + round)
                    }
                    // For Scripts/host-graph/killed-client.sh: the process ends in the middle of
                    // its calls without a word to anyone, as a killed one does.
                    #if !os(Windows)
                        if let calls = host.environment["ROS2_HOST_ENDS_AFTER_CALLS"].flatMap(Int64.init),
                            round + 1 == calls
                        {
                            FileHandle.standardError.write(Data("ended without a word after \(calls) calls\n".utf8))
                            _exit(0)
                        }
                    #endif
                } catch ServiceError.timeout {
                    lost.append(round)
                }
            }
            XCTAssertEqual(lost, [], "first calls without an answer, of \(count)")
        }

        /// The first call of a new participant, the moment discovery lets it through: the
        /// host hears of the participant, its request writer and its reply reader for the
        /// first time, in messages that can arrive in either order. A server on
        /// rmw_fastrtps_cpp holds its answer for a reply reader that the request names; a
        /// request that cannot name it (a stock CycloneDDS) waits before it goes out
        /// (`DDSRequestExchange.settleTime`). Without either, 3 of 900 such calls got no
        /// answer.
        func testTheFirstCallOfANewParticipant() async throws {
            let count = (Int64(host.environment["ROS2_HOST_FIRST_CALLS"] ?? "") ?? 100) / 5
            // No node of Humble describes a type.
            let described: Report.Endpoint? =
                try host.distro == .humble
                ? nil
                : {
                    let path = try XCTUnwrap(host.environment["ROS2_HOST_REPORT"])
                    let report = try JSONDecoder().decode(
                        Report.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
                    return try XCTUnwrap(report.services.first { $0.node == "/gt34/graph_node" })
                }()
            var lost: [Int64] = []
            for round in 0..<count {
                let context = try await host.makeContext()
                let node = try await context.createNode(name: "fresh", namespace: "/tools")
                do {
                    if let described, round % 2 == 1 {
                        let answer = try await node.typeDescription(
                            of: described.type, typeHash: described.hash, fromNode: "graph_node", namespace: "/gt34",
                            timeout: .seconds(4))
                        XCTAssertTrue(answer.successful)
                    } else {
                        let client = try await node.createClient(AddTwoIntsSrv.self, name: "/hs/add")
                        try await client.waitForService(timeout: .seconds(10))
                        let sum = try await client.call(.init(a: 7, b: round), timeout: .seconds(3)).sum
                        XCTAssertEqual(sum, 7 + round)
                    }
                } catch ServiceError.timeout {
                    lost.append(round)
                } catch ServiceError.handlerFailed("Timeout") {
                    lost.append(round)  // what a call that timed out throws over Zenoh
                }
                await context.shutdown()
            }
            XCTAssertEqual(lost, [], "first calls without an answer, of \(count)")
        }

        /// Requests that start with a string, and with nested messages and arrays: what a
        /// server reads with every field off when the request is in the other mapping.
        func testCallsOfDescribedTypes() async throws {
            try XCTSkipIf(host.distro == .humble, "no node of Humble describes a type")
            let (setBool, setBoolType) = try await describedClient("/hs/set_bool", "std_srvs/srv/SetBool")
            let on = try DynamicMessage(
                type: setBoolType.response,
                data: await setBool.call(setBoolType.request.encode(["data": true]), timeout: .seconds(10)))
            XCTAssertEqual(on.value(ofField: "success")?.number, 1)
            guard case .string("on") = on.value(ofField: "message") else { return XCTFail("\(on)") }

            let (plan, planType) = try await describedClient("/hs/plan", "nav_msgs/srv/GetPlan")
            func pose(_ frame: String, _ x: Double) -> DynamicContent {
                ["header": ["frame_id": .string(frame)], "pose": ["position": ["x": .float(x), "y": 2.5]]]
            }
            let request = try planType.request.encode([
                "start": pose("map", 1.25), "goal": pose("odom", -4), "tolerance": 0.5,
            ])
            let path = try DynamicMessage(
                type: planType.response, data: await plan.call(request, timeout: .seconds(10)))
            XCTAssertEqual(path.trailingByteCount, 0)
            guard case .message(let planned) = path.value(ofField: "plan"),
                case .message(let header) = planned.value(ofField: "header"),
                case .string("map") = header.value(ofField: "frame_id"),
                case .array(let poses) = planned.value(ofField: "poses")
            else { return XCTFail("\(path)") }
            let places = poses.map { stamped -> [String] in
                guard case .message(let stamped) = stamped,
                    case .message(let header) = stamped.value(ofField: "header"),
                    case .string(let frame) = header.value(ofField: "frame_id"),
                    case .message(let pose) = stamped.value(ofField: "pose"),
                    case .message(let position) = pose.value(ofField: "position"),
                    let x = position.value(ofField: "x")?.number, let y = position.value(ofField: "y")?.number
                else { return [] }
                return [frame, "\(x)", "\(y)"]
            }
            XCTAssertEqual(places, [["map", "1.25", "2.5"], ["odom", "-4.0", "2.5"]])

            let (camera, cameraType) = try await describedClient("/hs/camera_info", "sensor_msgs/srv/SetCameraInfo")
            let info: DynamicContent = [
                "header": ["frame_id": "camera"], "height": 480, "width": 640, "distortion_model": "plumb_bob",
                "d": [0.5, -0.25], "k": [0, 0, 0, 0, 2.5, 0, 0, 0, 0], "roi": ["width": 320],
            ]
            let set = try DynamicMessage(
                type: cameraType.response,
                data: await camera.call(cameraType.request.encode(["camera_info": info]), timeout: .seconds(10)))
            XCTAssertEqual(set.value(ofField: "success")?.number, 1)
            guard case .string("plumb_bob") = set.value(ofField: "status_message") else { return XCTFail("\(set)") }
        }

        /// A megabyte each way: a reply and a request that cross in many fragments.
        func testALargeReplyAndALargeRequest() async throws {
            try XCTSkipIf(host.distro == .humble, "no node of Humble describes a type")
            let (map, mapType) = try await describedClient("/hs/map", "nav_msgs/srv/GetMap")
            let bytes = try await map.call(mapType.request.encode(), timeout: .seconds(30))
            XCTAssertGreaterThan(bytes.count, 1_000_000)
            let grid = try DynamicMessage(type: mapType.response, data: bytes)
            XCTAssertEqual(grid.trailingByteCount, 0)
            guard case .message(let occupancy) = grid.value(ofField: "map"),
                case .array(let cells) = occupancy.value(ofField: "data")
            else { return XCTFail("no map") }
            XCTAssertEqual(cells.count, 1_000_000)
            for index in [0, 1, 99, 100, 65_535, 65_536, 999_999] {
                XCTAssertEqual(cells[index].number, Double(index % 100), "cell \(index)")
            }

            let (setMap, setMapType) = try await describedClient("/hs/set_map", "nav_msgs/srv/SetMap")
            let side = 800
            let sent: DynamicContent = [
                "info": ["width": .int(Int64(side)), "height": .int(Int64(side))],
                "data": .elements((0..<(side * side)).map { .int(Int64($0 % 100)) }),
            ]
            let request = try setMapType.request.encode(["map": sent, "initial_pose": ["header": ["frame_id": "map"]]])
            XCTAssertGreaterThan(request.count, 600_000)
            let answer = try DynamicMessage(
                type: setMapType.response, data: await setMap.call(request, timeout: .seconds(30)))
            XCTAssertEqual(answer.value(ofField: "success")?.number, 1)
        }

        /// A goal with its feedback and its result: the three services of an action and its
        /// two topics.
        func testAnActionGoal() async throws {
            let client = try await node.createActionClient(FibonacciAction.self, name: "/hs/fibonacci")
            try await client.waitForActionServer(timeout: .seconds(10))
            let goal = try await client.sendGoal(.init(order: 8))
            let feedback = Box<[[Int32]]>([])
            let listening = Task {
                for await update in goal.feedback { feedback.append(update.sequence) }
            }
            guard case .succeeded(let result) = try await goal.result(timeout: .seconds(20)) else {
                return XCTFail("the goal did not succeed")
            }
            XCTAssertEqual(result.sequence, [0, 1, 1, 2, 3, 5, 8, 13, 21])
            listening.cancel()
            XCTAssertFalse(feedback.value.isEmpty)
            XCTAssertEqual(feedback.value.last, feedback.value.last.map { Array(result.sequence.prefix($0.count)) })
        }

        /// Calls and goals as a tool reads them that takes part in neither: the event topics of a
        /// service and of an action's service, and the feedback of an action, by the names and
        /// types of the graph. The types are no `package/msg/Name`.
        func testEventsAndFeedbackArriveAsRawMessages() async throws {
            func subscribe(to topic: String, _ typeName: String) async throws -> Box<[ROS2RawMessage]> {
                let received = Box<[ROS2RawMessage]>([])
                await eventually {
                    (try? await self.context.graph().topics.contains { $0.name == topic }) ?? false
                }
                let listed = try await context.graph().topics.filter { $0.name == topic }
                XCTAssertEqual(listed.map(\.typeName), [typeName])
                _ = try await node.createRawSubscription(topic: topic, typeName: typeName, qos: .default) {
                    received.append($0)
                }
                return received
            }
            /// What the events tell of: 1 is a request a server received, 2 a response it sent.
            func kinds(_ events: Box<[ROS2RawMessage]>) -> Set<UInt8> {
                Set(events.value.map { $0.data[$0.data.startIndex + 4] })
            }
            let events = try await subscribe(to: "/hs/set_bool/_service_event", "std_srvs/srv/SetBool_Event")
            let feedback = try await subscribe(
                to: "/hs/fibonacci/_action/feedback", "example_interfaces/action/Fibonacci_FeedbackMessage")

            // The client is matched before the call; the subscription may not be yet.
            let (setBool, type) = try await describedClient("/hs/set_bool", "std_srvs/srv/SetBool")
            let request = try type.request.encode(["data": .bool(true)])
            for _ in 0..<20 where kinds(events).count < 2 {
                _ = try await setBool.call(request, timeout: .seconds(10))
                await eventually(timeout: 0.5) { kinds(events).count == 2 }
            }
            XCTAssertEqual(kinds(events), [1, 2])
            XCTAssertNotNil(events.value.first?.sourceTimestamp)

            let action = try await node.createActionClient(FibonacciAction.self, name: "/hs/fibonacci")
            try await action.waitForActionServer(timeout: .seconds(10))
            let goal = try await action.sendGoal(.init(order: 8))
            _ = try await goal.result(timeout: .seconds(20))
            await waitUntil("no feedback arrived") { !feedback.value.isEmpty }
            // The encapsulation header, the goal's id, then the feedback.
            let first = try XCTUnwrap(feedback.value.first)
            let goalId = withUnsafeBytes(of: goal.goalId.uuid) { Array($0) }
            XCTAssertEqual(Array(first.data.dropFirst(4).prefix(16)), goalId)

            // The rclpy of Humble and Jazzy has no introspection of an action.
            if host.distro == .humble || host.distro == .jazzy { return }
            let goals = try await subscribe(
                to: "/hs/fibonacci/_action/send_goal/_service_event",
                "example_interfaces/action/Fibonacci_SendGoal_Event")
            for _ in 0..<20 where kinds(goals).count < 2 {
                _ = try await action.sendGoal(.init(order: 1)).result(timeout: .seconds(20))
                await eventually(timeout: 0.5) { kinds(goals).count == 2 }
            }
            XCTAssertEqual(kinds(goals), [1, 2])
        }

        /// Messages of a fixed size below 128 bytes, written at once: the last ones leave in a
        /// datagram that ends with them. The CycloneDDS of the Apple binaries fills a datagram
        /// up to 128 bytes, and a reader of rmw_fastrtps_cpp refuses a message of a fixed-size
        /// type that grew with it: every best-effort one, and most reliable ones of a burst.
        func testSmallMessagesWrittenAtOnceArrive() async throws {
            let counter = try await node.createClient(AddTwoIntsSrv.self, name: "/hs/count_small")
            try await counter.waitForService(timeout: .seconds(10))
            let reliabilities: [(topic: String, reliability: QoSProfile.Reliability)] = [
                ("/hs/small_best_effort", .bestEffort), ("/hs/small_reliable", .reliable),
            ]
            for (index, (topic, reliability)) in reliabilities.enumerated() {
                func count() async throws -> Int64 {
                    try await counter.call(.init(a: Int64(index), b: 0), timeout: .seconds(10)).sum
                }
                let publisher = try await node.createPublisher(
                    Vector3.self, topic: topic,
                    qos: QoSProfile(reliability: reliability, durability: .volatile, history: .keepLast(100)))
                // Matched once something arrives; 100 ms apart, a reliable one is followed by a heartbeat.
                var before: Int64 = 0
                for _ in 0..<100 where before == 0 {
                    try publisher.publish(Vector3(x: 0, y: 0, z: 0))
                    try await Task.sleep(for: .milliseconds(100))
                    before = try await count()
                }
                XCTAssertGreaterThan(before, 0, "nothing arrived on \(topic)")
                // What was still on its way before the burst.
                try await Task.sleep(for: .milliseconds(300))
                before = try await count()

                for i in 0..<100 { try publisher.publish(Vector3(x: Double(i), y: 1, z: 2)) }
                var arrived: Int64 = 0
                for _ in 0..<50 where arrived < 100 {
                    try await Task.sleep(for: .milliseconds(100))
                    arrived = try await count() - before
                }
                if reliability == .reliable {
                    XCTAssertEqual(arrived, 100, topic)
                } else {
                    // Best effort: a busy machine may drop a few.
                    XCTAssertGreaterThanOrEqual(arrived, 80, topic)
                }
            }
        }

        /// A goal cancelled while it runs.
        func testAnActionGoalIsCancelled() async throws {
            let client = try await node.createActionClient(FibonacciAction.self, name: "/hs/fibonacci")
            try await client.waitForActionServer(timeout: .seconds(10))
            // 40 numbers at 50 ms each: far from done when the cancel arrives.
            let goal = try await client.sendGoal(.init(order: 40))
            try await Task.sleep(for: .milliseconds(300))
            try await goal.cancel()
            guard case .canceled = try await goal.result(timeout: .seconds(20)) else {
                return XCTFail("the goal was not cancelled")
            }
        }
    }
#endif
