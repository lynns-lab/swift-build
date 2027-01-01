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

import SWBUtil
import SWBMacro

final class WorkspaceSettingsCache: Sendable {
    unowned private let workspaceContext: WorkspaceContext
    let sdkRegistry: WorkspaceContextSDKRegistry
    private let externalDiagnostics = Registry<Path, [Diagnostic]>()
    private let overridingSDKDiagnostics: [Diagnostic]
    private let macroConfigFileLoader: MacroConfigFileLoader

    init(workspaceContext: WorkspaceContext, overridingSDKsDir: Path?) {
        self.workspaceContext = workspaceContext
        self.macroConfigFileLoader = workspaceContext.macroConfigFileLoader

        // The core's diagnostics engine is frozen after initialization.
        let sdkDiagnostics = DiagnosticsEngine()
        let delegate = CoreRegistryDelegate(core: workspaceContext.core, diagnosticsEngine: .init(sdkDiagnostics))
        self.sdkRegistry = WorkspaceContextSDKRegistry(coreSDKRegistry: workspaceContext.core.sdkRegistry, delegate: delegate, userNamespace: workspaceContext.workspace.userNamespace, overridingSDKsDir: overridingSDKsDir) { [weak workspaceContext] path in
            workspaceContext?.didRegisterExternalSDK(path)
        }
        // Overrides load synchronously. Only the external registry can emit diagnostics later.
        overridingSDKDiagnostics = sdkDiagnostics.diagnostics
        sdkDiagnostics.addHandler { [externalDiagnostics] diagnostic in
            guard case .path(let path, _) = diagnostic.location else { return }
            externalDiagnostics.update(path, update: { $0 + [diagnostic] }, default: { [] })
        }
    }

    // Settings decide whether a failed lookup matters. A project SDK can be overridden
    // and an unavailable additional SDK is a warning.
    func sdkLookupFailure(_ message: String, at path: Path) -> String {
        if let diagnostic = externalDiagnostics[path]?.last(where: { $0.behavior == .error }) {
            return "\(message) (\(diagnostic.data.description))"
        }
        return message
    }

    func sdkDiagnostics(for settings: some Sequence<Settings>) -> [Diagnostic] {
        guard !externalDiagnostics.isEmpty else { return overridingSDKDiagnostics }
        var diagnostics = OrderedSet(overridingSDKDiagnostics)
        for settings in settings {
            for path in settings.sdkInputs?.selectedPaths ?? [] {
                diagnostics.append(contentsOf: (externalDiagnostics[path] ?? []).filter { $0.behavior == .warning })
            }
        }
        return diagnostics.elements
    }

    struct MacroConfigCacheKey: Equatable, Hashable {
        /// The path of the macro config file being loaded.
        let path: Path

        /// The ordered list of search paths in which to look for other macro config files being included by the macro config file being loaded.
        let searchPaths: [Path]
    }

    struct SettingsCacheKey: Equatable, Hashable {
        /// The parameter these settings are for.
        let parameters: BuildParameters

        /// The project GUID the settings are for.
        let projectGUID: String?

        /// The target GUID the settings are for, if any.
        let targetGUID: String?

        /// The purpose of the settings.
        let purpose: SettingsPurpose

        /// The provisioning task inputs contributing to the settings.
        let provisioningTaskInputs: ProvisioningTaskInputs?

        /// Additional properties imparted by dependencies.
        let impartedBuildProperties: [ImpartedBuildProperties]?

        // Information about consumed artifact bundles
        let artifactBundleInfo: [ArtifactBundleInfo]?

        // The compilation caching settings imposed by dependents.
        let compilationCachingInfo: CompilationCachingInfo?

        // Using just this instead of all of `impartedBuildProperties` for equality should be fine, because we should only be seeing the same
        // `impartedBuildProperties` each time when looking up cached settings.
        private var impartedMacroDeclarations: [[MacroDeclaration]]? {
            return impartedBuildProperties?.map { return Array($0.buildSettings.valueAssignments.keys) }
        }

        static func == (lhs: SettingsCacheKey, rhs: SettingsCacheKey) -> Bool {
            return lhs.parameters == rhs.parameters && lhs.projectGUID == rhs.projectGUID && lhs.targetGUID == rhs.targetGUID && lhs.purpose == rhs.purpose && lhs.provisioningTaskInputs == rhs.provisioningTaskInputs && lhs.impartedMacroDeclarations == rhs.impartedMacroDeclarations && lhs.artifactBundleInfo == rhs.artifactBundleInfo && lhs.compilationCachingInfo == rhs.compilationCachingInfo
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(parameters)
            hasher.combine(projectGUID)
            hasher.combine(targetGUID)
            hasher.combine(provisioningTaskInputs)
            hasher.combine(purpose)
            hasher.combine(impartedMacroDeclarations)
            hasher.combine(artifactBundleInfo)
            hasher.combine(compilationCachingInfo)
        }
    }

    /// Get the cached settings for the given parameters, without considering the context of any project/target.
    public func getCachedSettings(_ parameters: BuildParameters, buildRequestContext: BuildRequestContext, purpose: SettingsPurpose, filesSignature: ([Path]) -> FilesSignature) -> Settings {
        let key = SettingsCacheKey(parameters: parameters, projectGUID: nil, targetGUID: nil, purpose: purpose, provisioningTaskInputs: nil, impartedBuildProperties: nil, artifactBundleInfo: nil, compilationCachingInfo: nil)

        // Check if there were any changes in used xcconfigs
        return settingsCache.getOrInsert(key, isValid: { settings in filesSignature(settings.inputPathsAffectingSettings) == settings.inputPathsAffectingSettingsSignature }) {
            let settingsContext = SettingsContext(.build, project: nil, target: nil)
            return Settings(workspaceContext: workspaceContext, buildRequestContext: buildRequestContext, parameters: parameters, settingsContext: settingsContext, purpose: purpose, provisioningTaskInputs: nil, impartedBuildProperties: nil)
        }
    }

    /// Private method to get the cached settings for the given parameters, project, and target.
    ///
    /// - remark: This is internal so that clients don't somehow call this with a project which doesn't match the target, except for `BuildRequestContext` which has a cover method for it.  There are public methods covering this one.
    internal func getCachedSettings(_ parameters: BuildParameters, project: Project, target: Target?, purpose: SettingsPurpose, provisioningTaskInputs: ProvisioningTaskInputs?, impartedBuildProperties: [ImpartedBuildProperties]?, artifactBundleInfo: [ArtifactBundleInfo]?, compilationCachingInfo: CompilationCachingInfo?, buildRequestContext: BuildRequestContext, filesSignature: ([Path]) -> FilesSignature) -> Settings {
        let key = SettingsCacheKey(parameters: parameters, projectGUID: project.guid, targetGUID: target?.guid, purpose: purpose, provisioningTaskInputs: provisioningTaskInputs, impartedBuildProperties: impartedBuildProperties, artifactBundleInfo: artifactBundleInfo, compilationCachingInfo: compilationCachingInfo)

        // Check if there were any changes in used xcconfigs
        return settingsCache.getOrInsert(key, isValid: { settings in filesSignature(settings.inputPathsAffectingSettings) == settings.inputPathsAffectingSettingsSignature }) {
            Settings(workspaceContext: workspaceContext, buildRequestContext: buildRequestContext, parameters: parameters, project: project, target: target, purpose: purpose, provisioningTaskInputs: provisioningTaskInputs, impartedBuildProperties: impartedBuildProperties, artifactBundleInfo: artifactBundleInfo, compilationCachingInfo: compilationCachingInfo)
        }
    }

    /// We use a `Lazy` as the value type to allow concurrent settings construction while still ensuring we only ever construct the settings for a particular configuration once, e.g. concurrent access to already constructed settings as well as concurrent setting construction.
    private let settingsCache = ScopedKeepAliveCache(HeavyCache<SettingsCacheKey, Lazy<Settings>>(timeToLive: Tuning.workspaceSettingsCacheTTL))

    func getCachedSettingsBoundProperties(_ parameters: BuildParameters, settingsContext: SettingsContext, buildRequestContext: BuildRequestContext, filesSignature: ([Path]) -> FilesSignature) -> SettingsBoundPropertiesResult {
        boundPropertiesCache.getOrInsert(SettingsBoundPropertiesCacheKey(parameters, settingsContext), isValid: { result in filesSignature(result.inputPaths) == result.inputPathsSignature }) {
            .compute(workspaceContext: workspaceContext, buildRequestContext: buildRequestContext, parameters: parameters, settingsContext: settingsContext)
        }
    }

    private let boundPropertiesCache = ScopedKeepAliveCache(HeavyCache<SettingsBoundPropertiesCacheKey, Lazy<SettingsBoundPropertiesResult>>(timeToLive: Tuning.workspaceSettingsCacheTTL))

    func keepAlive<R>(_ f: () throws -> R) rethrows -> R {
        try settingsCache.keepAlive {
            try boundPropertiesCache.keepAlive(f)
        }
    }

    func keepAlive<R>(_ f: () async throws -> R) async rethrows -> R {
        try await settingsCache.keepAlive {
            try await boundPropertiesCache.keepAlive(f)
        }
    }

    /// Get the cached parse information for an `xcconfig` file.
    ///
    /// The loaded table will be defined in the `userNamespace` of the workspace.
    func getCachedMacroConfigFile(_ path: Path, project: Project? = nil, context: MacroConfigLoadContext, filesSignature: ([Path]) -> FilesSignature) -> MacroConfigInfo {
        let searchPaths: [Path]
        if let project {
            searchPaths = [project.sourceRoot]
        } else {
            searchPaths = [Path]()
        }

        var info = macroConfigCache.getOrInsert(MacroConfigCacheKey(path: path, searchPaths: searchPaths), isValid: { info in filesSignature(info.dependencyPaths) == info.signature }) {
            macroConfigFileLoader.loadSettingsFromConfig(path: path, namespace: workspaceContext.workspace.userNamespace, searchPaths: searchPaths, filesSignature: filesSignature)
        }

        // If we failed to read the file, add a diagnostic. We do this outside `loadSettingsFromConfig` because we intentionally avoid passing the Xcode project path there to avoid polluting the cache key (two Xcode projects in the same directory which attempt to load the same config file perform idempotent work, but we want distinct error messages for each access attempt).
        if info.isFileReadFailure {
            let message: String
            switch context {
            case .commandLineConfiguration:
                message = "Unable to open file '\(path.str)' referenced by xcodebuild -xcconfig flag or OverridingXCConfigPath user default."
            case .environmentConfiguration:
                message = "Unable to open file '\(path.str)' referenced by XCODE_XCCONFIG_FILE environment variable."
            case .baseConfiguration:
                message = "Unable to open base configuration reference file '\(path.str)'."
            }
            info.diagnostics.append(Diagnostic(behavior: .error, location: project.map { project in .path(project.xcodeprojPath) } ?? .unknown, data: DiagnosticData(message)))
        }

        return info
    }

    private let macroConfigCache = HeavyCache<MacroConfigCacheKey, Lazy<MacroConfigInfo>>(timeToLive: Tuning.workspaceSettingsCacheTTL)

    // MARK: Stacked search paths caching

    struct StackedSearchPathsCacheKey: Equatable, Hashable {
        let context: String
        let platformIdentifier: String?
        let toolchainIdentifiers: [String]
    }

    public func getCachedStackedSearchPath(context: String, platform: Platform?, toolchains: [Toolchain], _ create: (_ platform: Platform?, _ toolchains: [Toolchain]) -> StackedSearchPath) -> StackedSearchPath {
        stackedSearchPathsRegistry.getOrInsert(.init(context: context, platform: platform, toolchains: toolchains)) {
            create(platform, toolchains)
        }
    }

    private let stackedSearchPathsRegistry = Registry<StackedSearchPathsCacheKey, StackedSearchPath>()
}

extension WorkspaceSettingsCache.StackedSearchPathsCacheKey {
    init(context: String, platform: Platform?, toolchains: [Toolchain]) {
        self.context = context
        self.platformIdentifier = platform?.identifier
        self.toolchainIdentifiers = toolchains.map(\.identifier)
    }
}
