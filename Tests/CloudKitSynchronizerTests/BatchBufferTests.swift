//
//  BatchBufferTests.swift
//  CloudKitSynchronizerTests
//

import Testing
import Dispatch
@testable import CloudKitSynchronizer

@Suite("BatchBuffer")
struct BatchBufferTests {

    @Test func reportsFullOnlyAtBatchSize() {
        let buffer = BatchBuffer<Int>(batchSize: 3)
        #expect(buffer.append(contentsOf: [1]) == false)
        #expect(buffer.append(contentsOf: [2]) == false)
        #expect(buffer.append(contentsOf: [3]) == true)
    }

    @Test func drainReturnsElementsInOrderAndEmpties() {
        let buffer = BatchBuffer<Int>(batchSize: 10)
        buffer.append(contentsOf: [1, 2])
        buffer.append(contentsOf: [3])
        #expect(buffer.drain() == [1, 2, 3])
        #expect(buffer.drain().isEmpty)
        #expect(buffer.append(contentsOf: [4]) == false)
    }

    @Test func concurrentAppendsAreNotLost() {
        let buffer = BatchBuffer<Int>(batchSize: 50)
        let drained = BatchBuffer<Int>(batchSize: .max)

        DispatchQueue.concurrentPerform(iterations: 1_000) { index in
            if buffer.append(contentsOf: [index]) {
                drained.append(contentsOf: buffer.drain())
            }
        }
        drained.append(contentsOf: buffer.drain())

        #expect(drained.drain().sorted() == Array(0..<1_000))
    }
}
