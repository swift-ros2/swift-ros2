// MockActionClient.swift
// In-memory TransportActionClient for SwiftROS2 umbrella unit tests.

import Foundation
import SwiftROS2Transport

final class MockActionClient: TransportActionClient, @unchecked Sendable {
    let name: String
    private let lock = NSLock()
    private var closed = false

    /// Decision returned by `sendGoal`.
    enum Acceptance {
        case accept
        case reject
    }

    /// The goals `cancelGoal` lists in `goals_canceling` when its return code is ERROR_NONE,
    /// given the goal the request names (`nil` for a sweep).
    typealias CancelListing = @Sendable (_ requested: [UInt8]?) -> [[UInt8]]

    /// What a server that accepted the cancel lists: the goal the request names.
    static let listsTheRequestedGoal: CancelListing = { requested in requested.map { [$0] } ?? [] }

    private let acceptance: Acceptance
    private let feedbackCDRs: [Data]
    private let statusUpdates: [Int8]
    private let getResultStatus: Int8
    private let getResultCDR: Data
    private let cancelReturnCode: Int8
    private let cancelListing: CancelListing
    /// Thrown by `getResult` instead of answering, when set.
    private let getResultError: (any Error)?

    init(
        name: String = "/mock_action",
        acceptance: Acceptance = .accept,
        feedbackCDRs: [Data] = [],
        statusUpdates: [Int8] = [],
        getResultStatus: Int8 = 4,  // succeeded
        getResultCDR: Data = Data(),
        cancelReturnCode: Int8 = 0,  // ERROR_NONE
        cancelListing: @escaping CancelListing = MockActionClient.listsTheRequestedGoal,
        getResultError: (any Error)? = nil
    ) {
        self.name = name
        self.getResultError = getResultError
        self.cancelReturnCode = cancelReturnCode
        self.cancelListing = cancelListing
        self.acceptance = acceptance
        self.feedbackCDRs = feedbackCDRs
        self.statusUpdates = statusUpdates
        self.getResultStatus = getResultStatus
        self.getResultCDR = getResultCDR
    }

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !closed
    }

    func waitForActionServer(timeout: Duration) async throws {}

    func sendGoal(
        goalId: [UInt8],
        goalCDR: Data,
        acceptanceTimeout: Duration
    ) async throws -> SendGoalAck {
        precondition(goalId.count == 16)
        var fbCont: AsyncStream<Data>.Continuation!
        let feedback = AsyncStream<Data> { fbCont = $0 }
        let fbContCap = fbCont!
        var stCont: AsyncStream<ActionStatusUpdate>.Continuation!
        let status = AsyncStream<ActionStatusUpdate> { stCont = $0 }
        let stContCap = stCont!

        switch acceptance {
        case .accept:
            // Yield seeded feedback / status frames asynchronously.
            let fbs = feedbackCDRs
            let sts = statusUpdates
            Task {
                for f in fbs {
                    fbContCap.yield(f)
                }
                fbContCap.finish()
            }
            Task {
                for s in sts {
                    stContCap.yield(ActionStatusUpdate(status: s))
                }
                stContCap.finish()
            }
            return SendGoalAck(
                accepted: true, stampSec: 1, stampNanosec: 2,
                feedback: feedback, status: status
            )
        case .reject:
            fbContCap.finish()
            stContCap.finish()
            return SendGoalAck(
                accepted: false, stampSec: 0, stampNanosec: 0,
                feedback: feedback, status: status
            )
        }
    }

    func getResult(goalId: [UInt8], timeout: Duration) async throws -> GetResultAck {
        if let getResultError { throw getResultError }
        return GetResultAck(status: getResultStatus, resultCDR: getResultCDR)
    }

    func cancelGoal(
        goalId: [UInt8]?,
        beforeStampSec: Int32?,
        beforeStampNanosec: UInt32?,
        timeout: Duration
    ) async throws -> CancelGoalAck {
        // Only ERROR_NONE comes with goals; the stamp is the one `sendGoal` accepts with.
        let listed = cancelReturnCode == 0 ? cancelListing(goalId) : []
        return CancelGoalAck(
            returnCode: cancelReturnCode,
            goalsCanceling: listed.map { (uuid: $0, stampSec: 1, stampNanosec: 2) }
        )
    }

    func close() throws {
        lock.lock()
        defer { lock.unlock() }
        closed = true
    }

    // MARK: - Convenience constructors used by tests

    static func makeAccepting(
        feedbackCDRs: [Data] = [],
        statusUpdates: [Int8] = [],
        getResultStatus: Int8 = 4,
        getResultCDR: Data = Data(),
        cancelReturnCode: Int8 = 0,
        cancelListing: @escaping CancelListing = MockActionClient.listsTheRequestedGoal,
        getResultError: (any Error)? = nil
    ) -> MockActionClient {
        return MockActionClient(
            acceptance: .accept,
            feedbackCDRs: feedbackCDRs,
            statusUpdates: statusUpdates,
            getResultStatus: getResultStatus,
            getResultCDR: getResultCDR,
            cancelReturnCode: cancelReturnCode,
            cancelListing: cancelListing,
            getResultError: getResultError
        )
    }

    static func makeRejecting() -> MockActionClient {
        return MockActionClient(acceptance: .reject)
    }
}
