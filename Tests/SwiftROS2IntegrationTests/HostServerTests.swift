import Foundation
import SwiftROS2
import SwiftROS2ExampleInterfaces
import SwiftROS2TestSupport
import TypeDescriptionInterfaces
import XCTest

#if SWIFT_ROS2_HAS_DDS
    import SwiftROS2DDS
#endif

#if !os(Windows)  // the script needs bash
    /// Services and an action that a node here serves and the real ROS 2 node of
    /// `Scripts/host-graph/service_node.py` calls, on whatever RMW that node runs. Skips
    /// without its environment:
    ///
    ///     ROS2_HOST_SERVICES=1 Scripts/host-graph/check.sh rmw_fastrtps_cpp swift test --filter HostServerTests
    ///
    /// The node calls when a test asks it to, through its `/hs/call_…` services, and gives
    /// the outcome as the sum. With rmw_fastrtps_cpp its requests are in the sample-identity
    /// mapping of DDS, which a server here answers where CycloneDDS can put a related sample
    /// identity on the reply (the CycloneDDS of swift-ros2's Apple binaries), and drops
    /// where it cannot (a stock CycloneDDS).
    final class HostServerTests: XCTestCase {
        /// What the node answers when the server here gave it no answer.
        private static let noAnswer: Int64 = -1

        private var host: Host!
        private var context: ROS2Context!
        private var node: ROS2Node!

        override func setUp() async throws {
            host = try Host()
            try XCTSkipUnless(host.environment["ROS2_HOST_SERVICES"] == "1", "Run check.sh with ROS2_HOST_SERVICES=1")
        }

        /// Makes the node of a test. A test calls it once it knows that it runs, so that a
        /// test that skips makes no participant: one that lives a few milliseconds can leave
        /// the CycloneDDS domain, which the next test's participant joins, without the
        /// endpoints of a Fast DDS node. Its discovery readers were the ones to ask that
        /// node for its discovery data, and those of a later participant start at the end of
        /// the first heartbeat (CycloneDDS 0.10 and 11). The tests after it then waited for
        /// the node's services in vain, for up to 50 s.
        private func start() async throws {
            context = try await host.makeContext()
            node = try await context.createNode(name: "server", namespace: "/hs/swift")
        }

        override func tearDown() async throws {
            await context?.shutdown()
        }

        /// Whether a client of the host's RMW gets an answer from a server here.
        private var answersTheHost: Bool {
            guard host.environment["ROS2_HOST_RMW"] == "rmw_fastrtps_cpp" else { return true }
            #if SWIFT_ROS2_HAS_DDS
                return DDSClient().writesRelatedIdentity
            #else
                return false
            #endif
        }

        private func skipUnlessTheHostIsAnswered() throws {
            try XCTSkipUnless(
                answersTheHost,
                "This CycloneDDS cannot put a related sample identity on a reply, which a client on rmw_fastrtps_cpp needs"
            )
        }

        /// A client of the service through which the node calls a server here.
        private func relay(_ name: String) async throws -> ROS2Client<AddTwoIntsSrv> {
            let client = try await node.createClient(AddTwoIntsSrv.self, name: "/hs/\(name)")
            try await client.waitForService(timeout: .seconds(10))
            return client
        }

        /// The alphabet, over and over: the text the node sends and expects.
        private static func letters(_ count: Int) -> String {
            String(decoding: (0..<count).map { UInt8(ascii: "a") + UInt8($0 % 26) }, as: UTF8.self)
        }

        private actor Fibonacci: ActionServerHandler {
            typealias Action = FibonacciAction
            /// The order of the one goal a test sends.
            private var order: Int32 = 0

            func handleGoal(_ goal: FibonacciAction.Goal) async -> GoalResponse {
                order = goal.order
                return .accept
            }

            func handleCancel(_ handle: ActionGoalHandle<FibonacciAction>) async -> CancelResponse { .accept }

            /// One number every 50 ms, as the node's own action server.
            func execute(_ handle: ActionGoalHandle<FibonacciAction>) async throws -> FibonacciAction.Result {
                var sequence: [Int32] = [0, 1]
                for _ in 1..<max(1, order) {
                    if await handle.isCancelRequested { throw CancellationError() }
                    sequence.append(sequence[sequence.count - 1] &+ sequence[sequence.count - 2])
                    try await handle.publishFeedback(.init(sequence: sequence))
                    try await Task.sleep(for: .milliseconds(50))
                }
                return .init(sequence: sequence)
            }
        }

        /// Calls one after another and at once, each with its own answer. Where a server
        /// here cannot answer the host's RMW, it does not run the request either: read in
        /// the other mapping, every field of it would be 16 bytes off.
        func testAServiceIsCalled() async throws {
            try await start()
            let served = Box<[Int64]>([])
            let service = try await node.createService(AddTwoIntsSrv.self, name: "/hs/swift/add") { request in
                served.append(request.a)
                return .init(sum: request.a + request.b)
            }
            defer { _ = service }
            let call = try await relay("call_add")

            guard answersTheHost else {
                let sum = try await call.call(.init(a: 5, b: 7), timeout: .seconds(30)).sum
                XCTAssertEqual(sum, Self.noAnswer)
                XCTAssertEqual(served.value, [])
                return
            }
            for a in Int64(1)...20 {
                let sum = try await call.call(.init(a: a, b: a * 1000), timeout: .seconds(30)).sum
                XCTAssertEqual(sum, a * 1001)
            }
            // 8 at a time: within the 10 samples a service's default QoS keeps.
            for start in stride(from: Int64(100), to: 164, by: 8) {
                try await withThrowingTaskGroup(of: (Int64, Int64).self) { group in
                    for a in start..<(start + 8) {
                        group.addTask { (a, try await call.call(.init(a: a, b: a * 1000), timeout: .seconds(30)).sum) }
                    }
                    for try await (a, sum) in group { XCTAssertEqual(sum, a * 1001) }
                }
            }
            XCTAssertEqual(served.value.count, 84)
        }

        /// The first call of a client the node makes for it. Over rmw_fastrtps_cpp the request
        /// can be here before the discovery data of the client's writer, and the request
        /// reader asks the writer for it then (10 of 40 such calls were lost before it did).
        /// It can also be here before the reply writer has matched the client's reply
        /// reader, and a reply written before that match goes nowhere: the server holds the
        /// reply for the reader that the request names.
        func testTheFirstRequestOfANewClient() async throws {
            try skipUnlessTheHostIsAnswered()
            try await start()
            let count = (Int64(host.environment["ROS2_HOST_FIRST_CALLS"] ?? "") ?? 100) / 2
            let service = try await node.createService(AddTwoIntsSrv.self, name: "/hs/swift/add") { request in
                .init(sum: request.a + request.b)
            }
            defer { _ = service }
            let call = try await relay("call_add_new_client")
            var wrong: [Int64: Int64] = [:]
            for a in 0..<count {
                let sum = try await call.call(.init(a: a, b: 5), timeout: .seconds(30)).sum
                if sum != a + 5 { wrong[a] = sum }
            }
            XCTAssertEqual(wrong, [:], "first calls with another outcome than the sum, of \(count)")
        }

        /// 600 KB in and a megabyte out: a request and a reply that cross in many fragments,
        /// each of which names the request or the reader beside its data.
        func testALargeRequestIsServedWithALargeReply() async throws {
            try skipUnlessTheHostIsAnswered()
            try await start()
            try XCTSkipIf(host.distro == .humble, "Humble has no type_description_interfaces")
            let (asked, answered) = (600_000, 1_000_000)
            let reply = Self.letters(answered)
            let got = Box<[Int]>([])
            let service = try await node.createService(GetTypeDescriptionSrv.self, name: "/hs/swift/echo") { request in
                got.append(request.typeName.utf8.count)
                var response = GetTypeDescriptionResponse()
                response.successful = request.typeName == Self.letters(request.typeName.utf8.count)
                response.failureReason = reply
                return response
            }
            defer { _ = service }
            let call = try await relay("call_large")
            let sum = try await call.call(.init(a: Int64(asked), b: Int64(answered)), timeout: .seconds(60)).sum
            XCTAssertEqual(sum, Int64(answered))
            XCTAssertEqual(got.value, [asked])
        }

        /// A goal with its feedback and its result: the three services of an action and its
        /// two topics.
        func testAnActionGoalIsServed() async throws {
            try skipUnlessTheHostIsAnswered()
            try await start()
            let server = try await node.createActionServer(
                FibonacciAction.self, name: "/hs/swift/fibonacci", handler: Fibonacci())
            defer { _ = server }
            let call = try await relay("call_fibonacci")
            let last = try await call.call(.init(a: 8, b: 0), timeout: .seconds(60)).sum
            XCTAssertEqual(last, 21)
        }

        /// A goal cancelled while it runs.
        func testAServedActionGoalIsCancelled() async throws {
            try skipUnlessTheHostIsAnswered()
            try await start()
            let server = try await node.createActionServer(
                FibonacciAction.self, name: "/hs/swift/fibonacci", handler: Fibonacci())
            defer { _ = server }
            let call = try await relay("call_fibonacci")
            // 40 numbers at 50 ms each: far from done when the cancel arrives.
            let cancelled = try await call.call(.init(a: 40, b: 1), timeout: .seconds(60)).sum
            XCTAssertEqual(cancelled, 1)
        }
    }
#endif
