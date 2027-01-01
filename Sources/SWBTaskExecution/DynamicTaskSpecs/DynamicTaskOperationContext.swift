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

import Foundation
package import SWBCore
package import SWBCAS
package import SWBUtil
import Synchronization

/// One queue per build lets key queries overlap compilation without overwhelming
/// the service when a hit fans out into many concurrent output downloads.
package final class CompilationCacheReads: Sendable {
    private typealias Waiter = Promise<Void, any Error>

    private struct State {
        var available: Int
        var waiting = Queue<Waiter>()
        var cancelled = false
    }

    private let state: SWBMutex<State>
    let isLimited: Bool

    package init() {
        let limit = SWBUtil.UserDefaults.compilationCachingMaxConcurrentReads
        state = SWBMutex(State(available: limit))
        isLimited = limit > 0
    }

    package var isCancelled: Bool { state.withLock { $0.cancelled } }

    // llbuild can cancel a build without cancelling the Swift tasks it detached.
    package func cancel() {
        let pending = state.withLock { state in
            state.cancelled = true
            let waiting = state.waiting
            state.waiting = []
            return waiting
        }
        for waiter in pending { waiter.fail(throwing: CancellationError()) }
    }

    package func perform<T>(_ operation: () async throws -> sending T) async throws -> T {
        guard isLimited else { return try await operation() }
        let waiter = try state.withLock { state throws -> Waiter? in
            guard !state.cancelled else { throw CancellationError() }
            if state.available > 0 {
                state.available -= 1
                return nil
            }
            let next = Waiter()
            state.waiting.append(next)
            return next
        }
        if let waiter {
            try await withTaskCancellationHandler {
                try await waiter.value
            } onCancel: {
                waiter.fail(throwing: CancellationError())
            }
        }
        defer { release() }
        try _Concurrency.Task.checkCancellation()
        guard !isCancelled else { throw CancellationError() }
        return try await operation()
    }

    private func release() {
        while let next = state.withLock({ state -> Waiter? in
            if let next = state.waiting.popFirst() { return next }
            state.available += 1
            return nil
        }) {
            // A waiter that already completed through cancellation needs no slot.
            if !next.fulfill() { return }
        }
    }
}

public final class DynamicTaskOperationContext {
    package private(set) var compilationCacheReads = CompilationCacheReads()
    private let core: Core
    package private(set) var clangModuleDependencyGraph: ClangModuleDependencyGraph
    package private(set) var swiftModuleDependencyGraph: SwiftModuleDependencyGraph
    package private(set) var compilationCachingUploader: CompilationCachingUploader
    package private(set) var compilationCachingDataPruner: CompilationCachingDataPruner
    package let definingTargetsByModuleName: [String: OrderedSet<ConfiguredTarget>]

    private let casPluginInstances: SWBMutex<[Path: ToolchainCASPlugin]> = .init([:])
    private let casInstances: SWBMutex<[CASOptions.CreationOptions: ToolchainCAS]> = .init([:])
    private let casfsIngestionCache: SWBMutex<[Path: String]> = .init([:])

    private struct SearchPathIngestionKey: Hashable {
        let path: Path
        let depth: Int
    }
    private let casfsSearchPathIngestionCache: SWBMutex<[SearchPathIngestionKey: String]> = .init([:])

    /// The build command of the current build.
    package private(set) var buildCommand: BuildCommand

    package init(core: Core, buildCommand: BuildCommand, definingTargetsByModuleName: [String: OrderedSet<ConfiguredTarget>]) {
        self.core = core
        self.buildCommand = buildCommand
        self.clangModuleDependencyGraph = ClangModuleDependencyGraph(core: core, definingTargetsByModuleName: definingTargetsByModuleName)
        self.swiftModuleDependencyGraph = SwiftModuleDependencyGraph()
        self.compilationCachingUploader = CompilationCachingUploader()
        self.compilationCachingDataPruner = CompilationCachingDataPruner()
        self.definingTargetsByModuleName = definingTargetsByModuleName
    }

    // The materializer owns remote reads. Replaying the plan on a compilation
    // lane must never start another download, even if the object was evicted.
    func planReplayCAS(options: CASOptions.CreationOptions) throws -> ToolchainCAS {
        var options = options
        if compilationCacheReads.isLimited { options.remoteServicePath = nil }
        return try getOrCreateCAS(options: options)
    }

    package func getOrCreateCAS(options: CASOptions.CreationOptions) throws -> ToolchainCAS {
        var opts = options
        if opts.pluginPath == nil {
            guard let pluginPath = core.lookupCASPluginPath() else {
                throw StubError.error("could not find CAS plugin path")
            }
            opts.pluginPath = pluginPath
        }

        return try casInstances.withLock { instances in
            try instances.getOrInsert(opts) {
                try createCAS(options: opts)
            }
        }
    }

    private func getOrCreateCASPlugin(pluginPath: Path) throws -> ToolchainCASPlugin {
        return try casPluginInstances.withLock { instances in
            try instances.getOrInsert(pluginPath) {
                try ToolchainCASPlugin(dylib: pluginPath)
            }
        }
    }

    private func createCAS(options: CASOptions.CreationOptions) throws -> ToolchainCAS {
        guard let pluginPath = options.pluginPath else {
            fatalError("caller should have resolved the plugin path")
        }
        let casPlugin = try getOrCreateCASPlugin(pluginPath: pluginPath)
        let pluginOpts: [String: String]
        if let servicePath = options.remoteServicePath {
            pluginOpts = ["remote-service-path": servicePath.str]
        } else {
            pluginOpts = [:]
        }
        return try casPlugin.createCAS(path: options.casPath, options: pluginOpts)
    }

    package func getCachedCASFSIngestion(_ path: Path) -> String? {
        return casfsIngestionCache.withLock { $0[path] }
    }

    package func setCachedCASFSIngestion(_ path: Path, rootID: String) {
        casfsIngestionCache.withLock{ $0[path] = rootID }
    }

    package func getCachedCASFSSearchPathIngestion(_ path: Path, depth: Int) -> String? {
        return casfsSearchPathIngestionCache.withLock { $0[SearchPathIngestionKey(path: path, depth: depth)] }
    }

    package func setCachedCASFSSearchPathIngestion(_ path: Path, depth: Int, rootID: String) {
        casfsSearchPathIngestionCache.withLock { $0[SearchPathIngestionKey(path: path, depth: depth)] = rootID }
    }

    @discardableResult package func waitForCompletion() async -> DynamicTaskOperationContextCompletionToken {
        await self.clangModuleDependencyGraph.waitForCompletion()
        await self.swiftModuleDependencyGraph.waitForCompletion()
        await self.compilationCachingUploader.waitForCompletion()
        await self.compilationCachingDataPruner.waitForCompletion()
        return DynamicTaskOperationContextCompletionToken()
    }

    package func reset(buildCommand: BuildCommand, completionToken: consuming DynamicTaskOperationContextCompletionToken) {
        completionToken.run {
            self.buildCommand = buildCommand
            self.clangModuleDependencyGraph = ClangModuleDependencyGraph(core: core, definingTargetsByModuleName: clangModuleDependencyGraph.definingTargetsByModuleName)
            self.swiftModuleDependencyGraph = SwiftModuleDependencyGraph()
            self.compilationCacheReads = CompilationCacheReads()
            self.compilationCachingUploader = CompilationCachingUploader()
            self.compilationCachingDataPruner = CompilationCachingDataPruner()
            self.casPluginInstances.withLock { $0.removeAll() }
            self.casInstances.withLock { $0.removeAll() }
            self.casfsIngestionCache.withLock { $0.removeAll() }
            self.casfsSearchPathIngestionCache.withLock { $0.removeAll() }
        }
    }

    /// Reports that the listing of `directory` changed since the previous build, to the clang and Swift dependency scanners.
    package func addInvalidatedDirectory(_ directory: Path) {
        clangModuleDependencyGraph.addInvalidatedDirectory(directory)
        swiftModuleDependencyGraph.addInvalidatedDirectory(directory)
    }

    func readSerializedDiagnostics(at path: Path, workingDirectory: Path, appendToOutputStream: Bool, attachmentInfo: LibclangDiagnosticAttachmentInfo?, fs: any FSProxy) -> [Diagnostic] {
        do {
            // Some compilers write an empty file when there are no diagnostics, which is rejected by libclang.
            guard try fs.exists(path) && fs.getFileSize(path).count > 0 else {
                return []
            }
            guard let toolchain = core.toolchainRegistry.defaultToolchain else {
                throw StubError.error("unable to find libclang (no default toolchain)")
            }
            let libclangPath = try toolchain.lookup(subject: .library(basename: "clang"), operatingSystem: core.hostOperatingSystem)
            guard let libClang = core.lookupLibclang(path: libclangPath).libclang else {
                throw StubError.error("unable to open libclang: '\(libclangPath.str)'")
            }
            let serializedDiagnostics = try libClang.loadDiagnostics(filePath: path.str).map {
                Diagnostic($0, workingDirectory: workingDirectory, appendToOutputStream: appendToOutputStream, attachmentInfo: attachmentInfo)
            }
            return serializedDiagnostics
        } catch {
            return []
        }
    }
}

/// Opaque "token" used to enforce that ``DynamicTaskOperationContext/waitForCompletion()`` is always called immediately prior to invoking ``DynamicTaskOperationContext/reset(completionToken:)``.
package struct DynamicTaskOperationContextCompletionToken: Sendable {
    fileprivate init() { }
    consuming fileprivate func run(body: () -> Void) {
        body()
    }
}
