import Foundation
import XCTest

@testable import SwiftROS2Transport
@testable import SwiftROS2Zenoh

#if canImport(Darwin) || canImport(Glibc)

    /// The client keeps what is declared through it, to undeclare it with the session, and lets go
    /// of a handle that has been closed.
    final class ZenohClosedHandleTests: XCTestCase {
        func testAClosedHandleIsReleasedAndAnOpenOneIsKept() throws {
            let router = try FakeZenohRouter()
            defer { router.close() }
            let client = ZenohClient()
            try client.open(locator: router.locator)
            defer { try? client.close() }
            try router.waitForSession()

            let key = "swift_ros2_test/closed_handles"
            try check("subscriber") {
                let handle = try client.subscribe(keyExpr: "\(key)/subscriber") { _ in }
                return (handle, handle.close)
            }
            try check("liveliness token") {
                let handle = try client.declareLivelinessToken("\(key)/token")
                return (handle, handle.close)
            }
            try check("queryable") {
                let handle = try client.declareQueryable("\(key)/queryable") { _ in }
                return (handle, handle.close)
            }
            try check("publisher") {
                let handle = try client.declarePublisher(
                    "\(key)/publisher", options: ZenohPublisherOptions(blockOnCongestion: true))
                return (handle, handle.close)
            }
        }

        private func check(_ kind: String, _ declare: () throws -> (AnyObject, close: () throws -> Void)) throws {
            weak var closed: AnyObject?
            weak var open: AnyObject?
            do {
                let (handle, close) = try declare()
                closed = handle
                open = try declare().0
                try close()
            }
            XCTAssertNil(closed, "the client still holds the closed \(kind)")
            XCTAssertNotNil(open, "the client let go of an open \(kind)")
        }
    }

#endif
