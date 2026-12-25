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
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let first = _Concurrency.Task<Void, any Error> {
            try await reads.perform {
                started.continuation.finish()
                for await _ in release.stream {}
                throw CancellationError()
            }
        }
        defer { release.continuation.finish() }
        for await _ in started.stream {}
        let cancelled = _Concurrency.Task {
            try await reads.perform {
                Issue.record("A cancelled request reached the remote cache")
            }
        }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        release.continuation.finish()
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(try await reads.perform { 42 } == 42)
    }

    @Test
    func cancellingABuildStopsPendingCacheReads() async throws {
        let reads = UserDefaults.withEnvironment(["CompilationCachingMaxConcurrentReads": "1"]) {
            CompilationCacheReads()
        }
        let started = AsyncStream<Void>.makeStream()
        let finish = AsyncStream<Void>.makeStream()
        async let active = reads.perform {
            started.continuation.finish()
            for await _ in finish.stream {}
            return 1
        }
        for await _ in started.stream {}
        async let waiting = reads.perform {
            Issue.record("The cancelled build started another request")
            return 2
        }
        reads.cancel()
        finish.continuation.finish()
        let result = try await active
        #expect(result == 1)
        do {
            _ = try await waiting
            Issue.record("The pending cache read should have been cancelled")
        } catch is CancellationError {}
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
