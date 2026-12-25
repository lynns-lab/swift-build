//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift open source project
//
// Copyright (c) 2025 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See http://swift.org/LICENSE.txt for license information
// See http://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

import Testing
import SWBTaskExecution
@_spi(Testing) import SWBUtil

@Suite
fileprivate struct TaskActionConcurrentExecutionTests {
    @Test
    func cancelledCacheReadDoesNotConsumeTheNextSlot() async throws {
        let reads = UserDefaults.withEnvironment(["CompilationCachingMaxConcurrentReads": "1"]) {
            CompilationCacheReads()
        }
        let started = WaitCondition()
        let release = WaitCondition()
        let first = _Concurrency.Task<Void, any Error> {
            try await reads.perform {
                started.signal()
                await release.wait()
                throw CancellationError()
            }
        }
        defer { release.signal() }
        await started.wait()
        let cancelled = _Concurrency.Task {
            try await reads.perform {
                Issue.record("A cancelled request reached the remote cache")
            }
        }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        release.signal()
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(try await reads.perform { 42 } == 42)
    }

    @Test
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    func cancellingABuildStopsPendingCacheReads() async throws {
        let reads = UserDefaults.withEnvironment(["CompilationCachingMaxConcurrentReads": "1"]) {
            CompilationCacheReads()
        }
        let release = WaitCondition()
        let first = _Concurrency.Task.immediate {
            try await reads.perform { await release.wait() }
        }
        defer { release.signal() }
        // Start the second request up to its suspension point before cancelling the build.
        let waiting = _Concurrency.Task.immediate {
            try await reads.perform { Issue.record("The cancelled build started another request") }
        }
        reads.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        release.signal()
        try await first.value
    }

    /// A task action carrying per-execution mutable state must vend a distinct
    /// instance per build engine, so concurrent engines sharing a memoized
    /// action don't race on that state.
    @Test
    func statefulActionIsolatesPerExecution() throws {
        let shared = SwiftDriverCompilationRequirementTaskAction()

        let copy = try #require(shared.copyForConcurrentExecution(), "stateful action must vend a per-execution copy")
        #expect(copy !== shared)
        #expect(type(of: copy) == type(of: shared))

        // Every request yields a distinct instance.
        let other = try #require(shared.copyForConcurrentExecution())
        #expect(copy !== other)
    }

    /// A stateless task action is safe to share, so it opts out of copying.
    @Test
    func statelessActionIsShared() {
        let action = CreateBuildDirectoryTaskAction()
        #expect(action.copyForConcurrentExecution() == nil)
    }
}
