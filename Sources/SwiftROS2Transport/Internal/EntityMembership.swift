// EntityMembership.swift
// Lets an entity that has closed leave the list of the node, session or client that keeps it.

import Foundation

/// The place of one entity in the list that its owner keeps: a node, a transport session or the
/// Zenoh client.
///
/// An owner keeps the entities made through it, so that they live without a reference of the app
/// and its teardown finds them. An entity that closes earlier has to leave that list, or the
/// owner holds every entity ever made through it until it goes away itself.
package final class EntityMembership: @unchecked Sendable {
    private let lock = NSLock()
    private var leave: (@Sendable () -> Void)?
    private var ended = false

    package init() {}

    /// Sets how the entity leaves the list it was just put on. Leaves it at once when the entity
    /// closed in between.
    package func join(leave: @escaping @Sendable () -> Void) {
        lock.lock()
        if !ended { self.leave = leave }
        let closedBefore = ended
        lock.unlock()
        if closedBefore { leave() }
    }

    /// Leaves the list. Called when the close is done, not when it starts, so that a teardown
    /// beside a close in progress still finds the entity.
    package func end() {
        lock.lock()
        ended = true
        let leave = leave
        self.leave = nil
        lock.unlock()
        leave?()
    }
}
