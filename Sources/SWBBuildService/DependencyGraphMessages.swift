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

import SWBBuildSystem
package import SWBCore
package import SWBProtocol
import SWBServiceCore
import SWBTaskConstruction
import SWBTaskExecution
import SWBUtil

private func constructTargetDependencyGraph(for targetGUIDs: [TargetGUID], in workspaceContext: WorkspaceContext, buildParameters: BuildParametersMessagePayload, includeImplicitDependencies: Bool, dependencyScope: DependencyScopeMessagePayload) async throws -> TargetDependencyGraph {
    var targets: [SWBCore.Target] = []
    for guid in targetGUIDs {
        guard let target = workspaceContext.workspace.target(for: guid.rawValue) else {
            throw MsgParserError.missingTarget(guid: guid.rawValue)
        }
        targets.append(target)
    }
    let parameters = try BuildParameters(from: buildParameters, core: workspaceContext.core)
    let buildRequestContext = BuildRequestContext(workspaceContext: workspaceContext)

    let scope: DependencyScope
    switch dependencyScope {
    case .workspace:
        scope = .workspace
    case .buildRequest:
        scope = .buildRequest
    }
    let buildGraph = await TargetDependencyGraph(workspaceContext: workspaceContext,
                                      buildRequest: BuildRequest(parameters: parameters,
                                                                 buildTargets: targets.map { BuildRequest.BuildTargetInfo(parameters: parameters, target: $0) }, dependencyScope: scope,
                                                                 continueBuildingAfterErrors: false,
                                                                 hideShellScriptEnvironment: true,
                                                                 useParallelTargets: false,
                                                                 useImplicitDependencies: includeImplicitDependencies,
                                                                 useDryRun: false),
                                      buildRequestContext: buildRequestContext)
    if buildGraph.hasErrors {
        throw StubError.error("unable to get target build graph:\n" + buildGraph.diagnostics.map { $0.diagnostic.formatLocalizedDescription(.debug) }.joined(separator: "\n"))
    }
    return buildGraph
}

struct ComputeDependencyClosureMsg: MessageHandler {
    func handle(request: Request, message: ComputeDependencyClosureRequest) async throws -> StringListResponse {
        let session = try request.session(for: message)
        guard let workspaceContext = session.workspaceContext else {
            throw MsgParserError.missingWorkspaceContext
        }
        let buildGraph = try await constructTargetDependencyGraph(for: message.targetGUIDs.map(TargetGUID.init(rawValue:)), in: workspaceContext, buildParameters: message.buildParameters, includeImplicitDependencies: message.includeImplicitDependencies, dependencyScope: message.dependencyScope)
        let guids = buildGraph.allTargets.map(\.target.guid)
        return StringListResponse(guids)
    }
}

// Maintained for message format compatibility only.
struct ComputeDependencyGraphMsg: MessageHandler {
    func handle(request: Request, message: ComputeDependencyGraphRequest) async throws -> DependencyGraphResponse {
        let session = try request.session(for: message)
        guard let workspaceContext = session.workspaceContext else {
            throw MsgParserError.missingWorkspaceContext
        }
        let buildGraph = try await constructTargetDependencyGraph(for: message.targetGUIDs, in: workspaceContext, buildParameters: message.buildParameters, includeImplicitDependencies: message.includeImplicitDependencies, dependencyScope: message.dependencyScope)
        var adjacencyList: [TargetGUID: [TargetGUID]] = [:]
        for configuredTarget in buildGraph.allTargets {
            adjacencyList[TargetGUID(rawValue: configuredTarget.target.guid), default: []].append(contentsOf: buildGraph.dependencies(of: configuredTarget).map { TargetGUID(rawValue: $0.target.guid) })
        }
        return DependencyGraphResponse(adjacencyList: adjacencyList)
    }
}


// Queued requests can outlive PIF replacement. Retain their inputs without the old context's caches.
package struct DependencyGraphRequestInputs: Sendable {
    private let core: Core
    private let workspace: SWBCore.Workspace
    private let fs: any FSProxy
    package let userInfo: UserInfo?
    package let systemInfo: SystemInfo?
    package let userPreferences: UserPreferences

    package init(workspaceContext: WorkspaceContext) {
        core = workspaceContext.core
        workspace = workspaceContext.workspace
        fs = workspaceContext.fs
        userInfo = workspaceContext.userInfo
        systemInfo = workspaceContext.systemInfo
        userPreferences = workspaceContext.userPreferences
    }

    package func requestKey(for message: NonBlockingComputeDependencyGraphRequest) -> DependencyGraphRequestCoordinator.RequestKey {
        // WORKAROUND: Xcode can change target references without updating parent PIF signatures
        // (https://github.com/lynnswap/swift-build/issues/61). Keep workspaces distinct until those signatures are fixed.
        .init(core: ObjectIdentifier(core), fs: ObjectIdentifier(fs), workspace: ObjectIdentifier(workspace), workspaceSignature: workspace.signature, userInfo: userInfo, systemInfo: systemInfo, userPreferences: userPreferences, request: .init(sessionHandle: message.sessionHandle, targetGUIDs: message.targetGUIDs, buildParameters: message.buildParameters, includeImplicitDependencies: message.includeImplicitDependencies, dependencyScope: message.dependencyScope))
    }

    package func makeWorkspaceContext() -> WorkspaceContext {
        let context = WorkspaceContext(core: core, workspace: workspace, fs: fs, processExecutionCache: ProcessExecutionCache())
        if let userInfo {
            context.updateUserInfo(userInfo)
        }
        if let systemInfo {
            context.updateSystemInfo(systemInfo)
        }
        context.updateUserPreferences(userPreferences)
        return context
    }
}

private func computeDependencyGraphResponse(for message: NonBlockingComputeDependencyGraphRequest, in workspaceContext: WorkspaceContext) async throws -> DependencyGraphResponse {
    let buildGraph = try await constructTargetDependencyGraph(for: message.targetGUIDs, in: workspaceContext, buildParameters: message.buildParameters, includeImplicitDependencies: message.includeImplicitDependencies, dependencyScope: message.dependencyScope)
    try _Concurrency.Task.checkCancellation()
    var adjacencyList: [TargetGUID: [TargetGUID]] = [:]
    for configuredTarget in buildGraph.allTargets {
        try _Concurrency.Task.checkCancellation()
        adjacencyList[TargetGUID(rawValue: configuredTarget.target.guid), default: []].append(contentsOf: buildGraph.dependencies(of: configuredTarget).map { TargetGUID(rawValue: $0.target.guid) })
    }
    return DependencyGraphResponse(adjacencyList: adjacencyList)
}

struct NonBlockingComputeDependencyGraphMsg: MessageHandler {
    func handle(request: Request, message: NonBlockingComputeDependencyGraphRequest) async throws -> VoidResponse {
        let session = try request.session(for: message)
        guard let workspaceContext = session.workspaceContext else {
            throw MsgParserError.missingWorkspaceContext
        }
        let buildParameters = try BuildParameters(from: message.buildParameters, core: workspaceContext.core)

        let requestForReply = Request(service: request.service, channel: message.responseChannel, name: "compute_dependency_graph")

        let isIndexRequest = buildParameters.action == .indexBuild
        let indexRequestKey: DependencyGraphRequestCoordinator.RequestKey?
        let operation: @Sendable () async throws -> DependencyGraphResponse
        if isIndexRequest {
            let inputs = DependencyGraphRequestInputs(workspaceContext: workspaceContext)
            indexRequestKey = inputs.requestKey(for: message)
            operation = {
                try await computeDependencyGraphResponse(for: message, in: inputs.makeWorkspaceContext())
            }
        } else {
            indexRequestKey = nil
            operation = {
                try await computeDependencyGraphResponse(for: message, in: workspaceContext)
            }
        }

        session.dependencyGraphRequestCoordinator.submit(lane: isIndexRequest ? .index : .foreground, priority: isIndexRequest ? .utility : .userInitiated, indexRequestKey: indexRequestKey, operation: operation) { outcome in
            switch outcome {
            case .success(let response):
                requestForReply.reply(response)
            case .failure(let description):
                requestForReply.reply(ErrorResponse("unable to compute dependency graph: \(description)"))
            case .cancelled:
                requestForReply.reply(VoidResponse())
            }
        }

        return VoidResponse()
    }
}
