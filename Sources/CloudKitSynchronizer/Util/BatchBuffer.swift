//
//  BatchBuffer.swift
//  CloudKitSynchronizer
//

import os

/// A thread-safe buffer that collects elements so they can be processed in batches.
///
/// Elements are appended one at a time from any thread. `append(contentsOf:)` reports
/// when the buffer has reached `batchSize`, and `drain()` atomically empties it.
/// Draining and processing happen outside the lock, so a slow consumer never blocks
/// producers for longer than an array append.
final class BatchBuffer<Element>: @unchecked Sendable {

    /// The number of buffered elements at which `append(contentsOf:)` returns `true`.
    let batchSize: Int

    // An unfair lock is the cheapest OS lock for short, uncontended critical sections.
    // Elements (e.g. `CKRecord`) aren't `Sendable`, so the unchecked accessors are used;
    // that's sound because the elements are only ever touched while the lock is held,
    // and ownership is handed off wholesale by `drain()`.
    private let elements = OSAllocatedUnfairLock<[Element]>(uncheckedState: [])

    init(batchSize: Int) {
        precondition(batchSize > 0, "batchSize must be positive")
        self.batchSize = batchSize
    }

    /// Adds elements to the buffer.
    /// - Returns: `true` if the buffer now holds at least `batchSize` elements and should be drained.
    @discardableResult
    func append(contentsOf newElements: [Element]) -> Bool {
        elements.withLockUnchecked { elements in
            elements.append(contentsOf: newElements)
            return elements.count >= batchSize
        }
    }

    /// Removes and returns everything currently buffered.
    func drain() -> [Element] {
        elements.withLockUnchecked { elements in
            let drained = elements
            elements.removeAll(keepingCapacity: true)
            return drained
        }
    }
}
