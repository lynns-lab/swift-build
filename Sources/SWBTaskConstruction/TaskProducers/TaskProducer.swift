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

public import SWBUtil
public import SWBCore
import struct SWBProtocol.BuildOperationTaskEnded
public import Foundation
public import SWBMacro
import Synchronization

/// A `TaskProducer` has two distinct phases that are used to create the necessary planning work.
enum TaskProducerPhase {
    /// Used to denote that the task producer is not currently under any particular phase.
    case none

    /// The planning phase allows all task producers to add information to their `TaskProducerContext` via the `prepare()` method. This allows information to be shared from one task producer to another without needing to create any direct dependency ordering. The only guarantee for ordering is that `generateTasks()` will not be called before all of the task producers have finished with their `planning` phase.
    case planning

    /// The task generation phase allows all of the task producers to create their respective tasks.
    case taskGeneration
}

/// A TaskProducer embodies a set of work which needs to be done create the tasks which, when run, will generate all or part of the product of a ProductPlan.
package protocol TaskProducer
{
    /// Immutable data available to the task producer.
    var context: TaskProducerContext { get }

    /// Additional paths which invalidate the build description
    var invalidationPaths: [Path] { get }

    /// Generates the tasks to run.
    func generateTasks() async -> [any PlannedTask]

    /// Allows for tasks to pre-plan any work that needs to be done, primarily for exposure to other task producers.
    func prepare() async
}

extension TaskProducer
{
    /// By default, most task producers should not need to make use of this functionality.
    package func prepare() async {}
}

/// Context of immutable data available to a task producer.
public class TaskProducerContext: StaleFileRemovalContext, BuildFileResolution
{
    /// The workspace context.
    public let workspaceContext: WorkspaceContext

    /// The configured target the task producer is creating tasks for.
    public let configuredTarget: ConfiguredTarget?

    /// The current phase the task producer is in.
    var phase: TaskProducerPhase = .none

    /// The project this context is for.
    public let project: Project?

    /// The high-level global build information.
    package let globalProductPlan: GlobalProductPlan

    var dynamicallyBuildingTargets: Set<Target> {
        return globalProductPlan.dynamicallyBuildingTargets
    }

    public var globalTargetInfoProvider: any GlobalTargetInfoProvider {
        return globalProductPlan
    }

    /// The delegate to use for creating tasks.
    ///
    /// This is private because clients should only interact with it via the exposed forwarding methods. This ensures that constraints on task construction (e.g., attachment to the target or phase ordering nodes) are followed.
    fileprivate let delegate: any TaskPlanningDelegate

    /// Tasks that mark that the 'prepare-for-index' module content output of a target is ready.
    /// This is only getting populated for an index build.
    var preparedForIndexModuleContentTasks: [any PlannedTask] = []

    // File type specs corresponding to compilation requirements
    let compilationRequirementOutputFileTypes: [FileTypeSpec]

    /// The build settings the task producer should use.
    public let settings: Settings

    public let filePathResolver: FilePathResolver

    /// The build rule set for file references (includes system rules as well as any custom rules).
    package let buildRuleSet: any BuildRuleSet

    /// The default working directory path to use.
    ///
    /// This is the directory containing the .xcodeproj of the project for the configured target.
    public var defaultWorkingDirectory: Path

    public var hasEnabledCASSandbox: Bool

    public var casSandboxDependenciesNode: PlannedPathNode? { nil }

    public var casSandboxDependenciesTasks: [any PlannedTask] = []

    public var casSandboxOutputs: [any PlannedTask] {
        state.withLock { $0.casSandboxOutputs }
    }

    public func addCASSandboxOutputs(_ task: any PlannedTask) {
        guard hasEnabledCASSandbox else { return }

        state.withLock { $0.casSandboxOutputs.append(task) }
    }

    public var casSandboxObjCOutputsNode: PlannedPathNode? { nil }

    public var casSandboxObjCOutputs: [any PlannedTask] {
        state.withLock { $0.casSandboxObjCOutputs }
    }

    public func addCASSandboxObjCOutputs(_ task: any PlannedTask) {
        guard hasEnabledCASSandbox else { return }

        state.withLock { $0.casSandboxObjCOutputs.append(task) }
    }

    // On-Demand Resources
    let onDemandResourcesEnabled: Bool
    let onDemandResourcesInitialInstallTags: Set<String>
    let onDemandResourcesPrefetchOrder: [String]

    /// The registry used for spec data caches.
    public let specDataCaches = Registry<Spec, any SpecDataCache>()

    /// Whether a task planned by this producer has requested frontend command line emission.
    var emitFrontendCommandLines: Bool

    /// Registers a path accessed during task construction.
    func access(path: Path) {
        state.withLock { _ = $0.accessedPaths.insert(path) }
    }

    /// Paths accessed during task construction that invalidate the build description.
    /// On the context so ephemeral producers are included.
    var accessedPaths: Set<Path> {
        state.withLock { $0.accessedPaths }
    }

    private struct State: Sendable {
        fileprivate var accessedPaths = Set<Path>()
        fileprivate var onDemandResourcesAssetPacks: [ODRTagSet: ODRAssetPackInfo] = [:]
        fileprivate var onDemandResourcesAssetPackSubPaths: [String: Set<String>] = [:]

        fileprivate var casSandboxOutputs: [any PlannedTask] = []
        fileprivate var casSandboxObjCOutputs: [any PlannedTask] = []

        /// The list of generated source files produced in this target.
        fileprivate var _generatedSourceFiles: [Path] = []

        /// The list of generated info plist additions produced in this target.
        fileprivate var _generatedInfoPlistContents: [Path] = []

        fileprivate var _generatedPrivacyContentFilePaths: Set<Path> = []

        /// The list of generated TBD files produced in this target.
        ///
        /// This is currently only ever done by Swift.
        fileprivate var _generatedTBDFiles: [String: [Path]] = [:]

        /// The map of architecture names to generated Swift Objective-C interface header files produced in this target.
        ///
        /// This is currently only ever done by Swift.
        fileprivate var _generatedSwiftObjectiveCHeaderFiles: [String: Path] = [:]

        /// The map of architecture names to generated Swift compile-time value metadata files produced in this target.
        /// Only ever done by Swift.
        fileprivate var _generatedGeneratedSwiftConstMetadataFiles: [String: [Path]] = [:]

        /// Virtual output nodes for shell script build phases that don't have any declared outputs.
        fileprivate var _shellScriptVirtualOutputs: [PlannedVirtualNode] = []

        /// The outputs of the tasks for this target prior to deferred task production.
        fileprivate var _outputsOfMainTaskProducers: [any PlannedNode] = []

        fileprivate var _taskValidationContext: (any TaskValidationContext)?

        /// The map of top-level binaries path, keyed by variant.
        fileprivate var _producedBinaryPaths: [String: Path] = [:]

        /// The map of dSYM paths, keyed by variant.
        fileprivate var _producedDSYMPaths: [String: Path] = [:]

        /// Output paths of headers actually copied into the product by the Copy Headers phase
        fileprivate var _producedHeaderPaths: Set<Path> = []

        /// The list of deferred task production blocks.
        fileprivate var _deferredProducers: [() async -> [any PlannedTask]] = []

        /// Whether we have transitioned to processing deferred tasks.
        fileprivate var _inDeferredMode = false

        /// Map of the files which are copied during the build, used for mapping diagnostics.
        fileprivate var _copiedPathMap: [String: Set<String>] = [:]

        /// The set of additional inputs for codesigning. These are tracked explicitly on the codesign task and are captured during the `.planning` phase.
        fileprivate var _additionalCodeSignInputs: OrderedSet<Path> = []

        /// Notes generated by the internal state of the task producer context.  These are harvested by the `BuildPlan` once all task producers have been run.
        ///
        /// This is an `OrderedSet` because the context is shared among all task producers for a target, and multiple producers could cause the same note to be emitted
        fileprivate(set) var notes = OrderedSet<String>()

        /// Warnings generated by the internal state of the task producer context.  These are harvested by the `BuildPlan` once all task producers have been run.
        ///
        /// This is an `OrderedSet` because the context is shared among all task producers for a target, and multiple producers could cause the same warning to be emitted
        fileprivate(set) var warnings = OrderedSet<String>()

        /// Errors generated by the internal state of the task producer context.  These are harvested by the `BuildPlan` once all task producers have been run.
        ///
        /// This is an `OrderedSet` because the context is shared among all task producers for a target, and multiple producers could cause the same error to be emitted .
        fileprivate(set) var errors = OrderedSet<String>()
    }

    /// Notes generated by the internal state of the task producer context.  These are harvested by the `BuildPlan` once all task producers have been run.
    ///
    /// This is an `OrderedSet` because the context is shared among all task producers for a target, and multiple producers could cause the same note to be emitted
    var notes: OrderedSet<String> {
        state.withLock { $0.notes }
    }

    /// Warnings generated by the internal state of the task producer context.  These are harvested by the `BuildPlan` once all task producers have been run.
    ///
    /// This is an `OrderedSet` because the context is shared among all task producers for a target, and multiple producers could cause the same warning to be emitted
    var warnings: OrderedSet<String> {
        state.withLock { $0.warnings }
    }

    /// Errors generated by the internal state of the task producer context.  These are harvested by the `BuildPlan` once all task producers have been run.
    ///
    /// This is an `OrderedSet` because the context is shared among all task producers for a target, and multiple producers could cause the same error to be emitted .
    var errors: OrderedSet<String> {
        state.withLock { $0.errors }
    }

    private let state = SWBMutex<State>(.init())

    /// The signature of the SDK's metadata files, computed on first use because it reads the file system and every task which reads the SDK asks for it.
    fileprivate let cachedSDKInputsSignature = LazyCache<TaskProducerContext, String> { context in
        if context.sparseSDKs.isEmpty {
            return context.sdk?.inputsSignature ?? ""
        }
        let paths = (context.sdk?.inputSignaturePaths ?? []) + context.sparseSDKs.flatMap(\.inputSignaturePaths)
        return FilesSignature(paths).hexString
    }

    // MARK: Bound Tool Specs.

    /// For a spec property which is represented by a `Result`, either return the concrete spec if it was found, or else log an error that an attempt to access a missing spec occurred and return nil.
    func specForResult<T: CommandLineToolSpec>(_ result: Result<T, any Error>) -> T? {
        switch result {
        case .success(let toolSpec):
            return toolSpec
        case .failure(let error):
            return state.withLock { state in
                state.errors.append("\(error)")
                return nil
            }
        }
    }

    public let appShortcutStringsMetadataCompilerSpec: AppShortcutStringsMetadataCompilerSpec?
    let appleScriptCompilerSpec: CommandLineToolSpec?
    public let clangSpec: ClangCompilerSpec
    public let clangAssemblerSpec: ClangCompilerSpec
    public let clangPreprocessorSpec: ClangCompilerSpec
    public let clangStaticAnalyzerSpec: ClangCompilerSpec
    public let entityLinkerToolSpec: CommandLineToolSpec
    public let ssafAnalyzerToolSpec: CommandLineToolSpec
    public let srcEditMergeToolSpec: CommandLineToolSpec
    public let ssafSourceTransformationSpec: ClangCompilerSpec
    public let clangModuleVerifierSpec: ClangCompilerSpec
    private let _clangStatCacheSpec: Result<ClangStatCacheSpec, any Error>
    var clangStatCacheSpec: ClangStatCacheSpec? { return specForResult(_clangStatCacheSpec) }
    public let codesignSpec: CodesignToolSpec
    private let _concatenateSpec: Result<ConcatenateToolSpec, any Error>
    var concatenateSpec: ConcatenateToolSpec? { return specForResult(_concatenateSpec) }
    public let copySpec: CopyToolSpec
    let copyPlistSpec: CommandLineToolSpec
    public let copyPngSpec: CommandLineToolSpec?
    public let copyTiffSpec: CommandLineToolSpec?
    let cppSpec: CommandLineToolSpec
    let createAssetPackManifestSpec: CreateAssetPackManifestToolSpec
    public let createBuildDirectorySpec: CreateBuildDirectorySpec
    public let ingestCASFSRootSpec: IngestCASFSRootSpec
    public let diffSpec: CommandLineToolSpec
    let dsymutilSpec: DsymutilToolSpec
    let infoPlistSpec: InfoPlistToolSpec
    let mergeInfoPlistSpec: MergeInfoPlistSpec
    let launchServicesRegisterSpec: CommandLineToolSpec?
    public let ldLinkerSpec: LdLinkerSpec
    public let libtoolLinkerSpec: LibtoolLinkerSpec
    public let lipoSpec: LipoToolSpec
    let prelinkedObjectLinkSpec: CommandLineToolSpec
    public let mkdirSpec: MkdirToolSpec
    let modulesVerifierSpec: ModulesVerifierToolSpec
    let clangModuleVerifierInputGeneratorSpec: ClangModuleVerifierInputGeneratorSpec
    let productPackagingSpec: ProductPackagingToolSpec
    let setAttributesSpec: SetAttributesSpec
    let shellScriptSpec: ShellScriptToolSpec
    let signatureCollectionSpec: SignatureCollectionSpec
    public let stripSpec: StripToolSpec
    public let swiftCompilerSpec: SwiftCompilerSpec
    let swiftHeaderToolSpec: SwiftHeaderToolSpec
    let swiftStdlibToolSpec: SwiftStdLibToolSpec
    private let _swiftABICheckerToolSpec: Result<SwiftABICheckerToolSpec, any Error>
    var swiftABICheckerToolSpec: SwiftABICheckerToolSpec? { return specForResult(_swiftABICheckerToolSpec) }
    private let _swiftABIGenerationToolSpec: Result<SwiftABIGenerationToolSpec, any Error>
    var swiftABIGenerationToolSpec: SwiftABIGenerationToolSpec? { return specForResult(_swiftABIGenerationToolSpec) }
    let symlinkSpec: SymlinkToolSpec
    let tapiSpec: TAPIToolSpec
    let tapiMergeSpec: CommandLineToolSpec
    let tapiStubifySpec: CommandLineToolSpec
    let touchSpec: CommandLineToolSpec
    public let unifdefSpec: UnifdefToolSpec
    let validateEmbeddedBinarySpec: ValidateEmbeddedBinaryToolSpec?
    let validateProductSpec: ValidateProductToolSpec?
    let processXCFrameworkLibrarySpec: ProcessXCFrameworkLibrarySpec
    public let processSDKImportsSpec: ProcessSDKImportsSpec
    public let writeFileSpec: WriteFileSpec
    private let _generateEmbedInCodeAccessorSpec: Result<GenerateEmbedInCodeAccessorSpec, any Error>
    public var generateEmbedInCodeAccessorSpec: GenerateEmbedInCodeAccessorSpec? { return specForResult(_generateEmbedInCodeAccessorSpec) }
    private let _documentationCompilerSpec: Result<CommandLineToolSpec, any Error>
    var documentationCompilerSpec: CommandLineToolSpec? { return specForResult(_documentationCompilerSpec) }
    private let _tapiSymbolExtractorSpec: Result<TAPISymbolExtractor, any Error>
    var tapiSymbolExtractor: TAPISymbolExtractor? { return specForResult(_tapiSymbolExtractorSpec) }
    private let _swiftSymbolExtractorSpec: Result<CommandLineToolSpec, any Error>
    var swiftSymbolExtractor: CommandLineToolSpec? { return specForResult(_swiftSymbolExtractorSpec) }
    private let _developmentAssetsSpec: Result<CommandLineToolSpec, any Error>
    public var developmentAssetsSpec: CommandLineToolSpec? { return specForResult(_developmentAssetsSpec) }
    private let _generateAppPlaygroundAssetCatalogSpec: Result<CommandLineToolSpec, any Error>
    var generateAppPlaygroundAssetCatalogSpec: CommandLineToolSpec? { return specForResult(_generateAppPlaygroundAssetCatalogSpec) }
    private let _realityAssetsCompilerSpec: Result<CommandLineToolSpec, any Error>
    public var realityAssetsCompilerSpec: CommandLineToolSpec? { return specForResult(_realityAssetsCompilerSpec) }

    private static func projectBuildRule(_ rule: BuildRule, settings: Settings, core: Core) throws -> (any BuildRuleCondition, any BuildRuleAction) {
        switch rule.actionSpecifier {
        case let .compiler(compilerSpecificationIdentifier):
            return try core.createSpecBasedBuildRule(rule.inputSpecifier, compilerSpecificationIdentifier, platform: settings.platform)
        case let .shellScript(contents, inputs, inputFileLists, outputs, outputFileLists, dependencyInfo, runOncePerArchitecture):
            return try core.createShellScriptBuildRule(rule.guid, rule.name, rule.inputSpecifier, contents, inputs, inputFileLists, outputs.map { ($0.path, $0.additionalCompilerFlags) }, outputFileLists, dependencyInfo, runOncePerArchitecture, platform: settings.platform, scope: settings.globalScope)
        }
    }

    /// Create the context for producing tasks independent of any particular target.
    ///
    /// - parameter workspaceContext: The containing workspace and context.
    /// - parameter globalProductPlan: The high-level global build information.
    /// - parameter delegate: The delegate to use for task construction.
    init(configuredTarget: ConfiguredTarget? = nil, workspaceContext: WorkspaceContext, globalProductPlan: GlobalProductPlan, delegate: any TaskPlanningDelegate)
    {
        self.workspaceContext = workspaceContext
        self.configuredTarget = configuredTarget
        self.globalProductPlan = globalProductPlan
        let settings = configuredTarget.map(globalProductPlan.getTargetSettings) ?? globalProductPlan.getWorkspaceSettings()
        self.settings = settings
        self.filePathResolver = settings.makeFilePathResolver(cacheResults: true)
        self.delegate = delegate

        // Construct a build ruleset from the built-in system rules (which may be different for different platforms), and for any custom rules from the target.
        //
        // FIXME: We could cache these.
        let projectBuildRules: [(any BuildRuleCondition, any BuildRuleAction)]
        if let configuredTarget, let asStandardTarget = configuredTarget.target as? StandardTarget {
            let settings = self.settings
            projectBuildRules = asStandardTarget.buildRules.compactMap { rule in
                do {
                    return try Self.projectBuildRule(rule, settings: settings, core: workspaceContext.core)
                } catch {
                    // FIXME: This probably should be an error, since the only case where the above calls can fail is if a spec is of the wrong type (code error) or fails to load (code error or potentially an Xcode installation issue). However, since projects could theoretically be relying on this behavior, we'll avoid changing it for now.
                    delegate.warning(.overrideTarget(configuredTarget), "\(error)")
                    return nil
                }
            }
        } else {
            projectBuildRules = []
        }
        self.buildRuleSet = LeveledBuildRuleSet(ruleSets: [
            BasicBuildRuleSet(rules: projectBuildRules),
            DisambiguatingBuildRuleSet(rules: settings.systemBuildRules, enableDebugActivityLogs: workspaceContext.userPreferences.enableDebugActivityLogs)
        ])

        self.project = configuredTarget.map { workspaceContext.workspace.project(for: $0.target) }
        self.defaultWorkingDirectory = settings.project?.sourceRoot ?? workspaceContext.workspace.path.dirname

        // On-Demand Resources
        self.onDemandResourcesEnabled = settings.globalScope.evaluate(BuiltinMacros.ENABLE_ON_DEMAND_RESOURCES)
        self.onDemandResourcesInitialInstallTags = Set(settings.globalScope.evaluate(BuiltinMacros.ON_DEMAND_RESOURCES_INITIAL_INSTALL_TAGS))
        self.onDemandResourcesPrefetchOrder = settings.globalScope.evaluate(BuiltinMacros.ON_DEMAND_RESOURCES_PREFETCH_ORDER)
        // Bind known tool specs.
        //
        // FIXME: These should really be bound even earlier, like in the spec cache. Or at least, we should throw here and just produce a dep graph error if any are missing.
        let domain = settings.platform?.name ?? ""
        self.appShortcutStringsMetadataCompilerSpec = workspaceContext.core.specRegistry.getSpec("com.apple.compilers.appshortcutstringsmetadata", domain: domain) as? AppShortcutStringsMetadataCompilerSpec
        self.appleScriptCompilerSpec = workspaceContext.core.specRegistry.getSpec("com.apple.compilers.osacompile", domain: domain) as? CommandLineToolSpec
        self.clangSpec = try! workspaceContext.core.specRegistry.getSpec(domain: domain, ofType: ClangCompilerSpec.self)
        self.clangAssemblerSpec = try! workspaceContext.core.specRegistry.getSpec(domain: domain, ofType: ClangAssemblerSpec.self)
        self.clangPreprocessorSpec = try! workspaceContext.core.specRegistry.getSpec(domain: domain, ofType: ClangPreprocessorSpec.self)
        self.clangStaticAnalyzerSpec = try! workspaceContext.core.specRegistry.getSpec(domain: domain, ofType: ClangStaticAnalyzerSpec.self)
        self.entityLinkerToolSpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.build-tools.clang-ssaf-linker", domain: domain, ofType: CommandLineToolSpec.self)
        self.ssafAnalyzerToolSpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.build-tools.clang-ssaf-analyzer", domain: domain, ofType: CommandLineToolSpec.self)
        self.srcEditMergeToolSpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.build-tools.clang-ssaf-src-edit-merge", domain: domain, ofType: CommandLineToolSpec.self)
        self.ssafSourceTransformationSpec = try! workspaceContext.core.specRegistry.getSpec(domain: domain, ofType: SSAFSourceTransformationSpec.self)
        self.clangModuleVerifierSpec = try! workspaceContext.core.specRegistry.getSpec(domain: domain, ofType: ClangModuleVerifierSpec.self)
        self._clangStatCacheSpec = Result { try workspaceContext.core.specRegistry.getSpec("com.apple.compilers.clang-stat-cache", ofType: ClangStatCacheSpec.self) }
        self.codesignSpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.build-tools.codesign", domain: domain, ofType: CodesignToolSpec.self)
        self._concatenateSpec = Result { try workspaceContext.core.specRegistry.getSpec("com.apple.build-tools.concatenate", ofType: ConcatenateToolSpec.self) }
        self.copySpec = try! workspaceContext.core.specRegistry.getSpec(domain: domain, ofType: CopyToolSpec.self)
        self.copyPlistSpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.build-tasks.copy-plist-file", domain: domain, ofType: CommandLineToolSpec.self)
        self.copyPngSpec = try? workspaceContext.core.specRegistry.getSpec("com.apple.build-tasks.copy-png-file", domain: domain, ofType: CommandLineToolSpec.self)
        self.copyTiffSpec = try? workspaceContext.core.specRegistry.getSpec("com.apple.build-tasks.copy-tiff-file", domain: domain, ofType: CommandLineToolSpec.self)
        self.cppSpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.compilers.cpp", domain: domain, ofType: CommandLineToolSpec.self)
        self.createAssetPackManifestSpec = try! workspaceContext.core.specRegistry.getSpec(CreateAssetPackManifestToolSpec.identifier, domain: domain, ofType: CreateAssetPackManifestToolSpec.self)
        self.createBuildDirectorySpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.tools.create-build-directory", domain: domain, ofType: CreateBuildDirectorySpec.self)
        self.ingestCASFSRootSpec = try! workspaceContext.core.specRegistry.getSpec(IngestCASFSRootSpec.identifier, domain: domain, ofType: IngestCASFSRootSpec.self)
        self.diffSpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.build-tools.diff", domain: domain, ofType: CommandLineToolSpec.self)
        self.dsymutilSpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.tools.dsymutil", domain: domain, ofType: DsymutilToolSpec.self)
        self.infoPlistSpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.tools.info-plist-utility", domain: domain, ofType: InfoPlistToolSpec.self)
        self.mergeInfoPlistSpec = try! workspaceContext.core.specRegistry.getSpec(MergeInfoPlistSpec.identifier, domain: domain, ofType: MergeInfoPlistSpec.self)
        self.launchServicesRegisterSpec = try? workspaceContext.core.specRegistry.getSpec("com.apple.build-tasks.ls-register-url", domain: domain, ofType: CommandLineToolSpec.self)
        self.ldLinkerSpec = try! workspaceContext.core.specRegistry.getSpec(domain: domain, ofType: LdLinkerSpec.self)
        self.libtoolLinkerSpec = try! workspaceContext.core.specRegistry.getSpec(domain: domain, ofType: LibtoolLinkerSpec.self)
        self.lipoSpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.xcode.linkers.lipo", domain: domain, ofType: LipoToolSpec.self)
        self.prelinkedObjectLinkSpec = try! workspaceContext.core.specRegistry.getSpec(PrelinkedObjectLinkSpec.identifier, domain: domain, ofType: CommandLineToolSpec.self)
        self.mkdirSpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.tools.mkdir", domain: domain, ofType: MkdirToolSpec.self)
        self.modulesVerifierSpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.build-tools.modules-verifier", domain: domain, ofType: ModulesVerifierToolSpec.self)
        self.clangModuleVerifierInputGeneratorSpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.build-tools.module-verifier-input-generator", domain: domain, ofType: ClangModuleVerifierInputGeneratorSpec.self)
        self.productPackagingSpec = try! workspaceContext.core.specRegistry.getSpec(domain: domain, ofType: ProductPackagingToolSpec.self)
        self.setAttributesSpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.build-tools.set-attributes", domain: domain, ofType: SetAttributesSpec.self)
        self.shellScriptSpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.commands.shell-script", domain: domain, ofType: ShellScriptToolSpec.self)
        self.signatureCollectionSpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.build-tools.signature-collection", domain: domain, ofType: SignatureCollectionSpec.self)
        self.stripSpec = workspaceContext.core.specRegistry.getSpec("com.apple.build-tools.strip", domain: domain) as! StripToolSpec
        self.swiftCompilerSpec = try! workspaceContext.core.specRegistry.getSpec(domain: domain, ofType: SwiftCompilerSpec.self)
        self.swiftHeaderToolSpec = try! workspaceContext.core.specRegistry.getSpec(SwiftHeaderToolSpec.identifier, domain: domain, ofType: SwiftHeaderToolSpec.self)
        self.swiftStdlibToolSpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.build-tools.swift-stdlib-tool", domain: domain, ofType: SwiftStdLibToolSpec.self)
        self._swiftABICheckerToolSpec = Result { try workspaceContext.core.specRegistry.getSpec("com.apple.build-tools.swift-abi-checker", domain: domain, ofType: SwiftABICheckerToolSpec.self) }
        self._swiftABIGenerationToolSpec = Result { try workspaceContext.core.specRegistry.getSpec("com.apple.build-tools.swift-abi-generation", domain: domain, ofType: SwiftABIGenerationToolSpec.self) }
        self.symlinkSpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.tools.symlink", domain: domain, ofType: SymlinkToolSpec.self)
        self.tapiSpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.build-tools.tapi.installapi", domain: domain, ofType: TAPIToolSpec.self)
        self.tapiMergeSpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.build-tools.tapi.merge", domain: domain, ofType: CommandLineToolSpec.self)
        self.tapiStubifySpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.build-tools.tapi.stubify", domain: domain, ofType: CommandLineToolSpec.self)
        self.touchSpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.tools.touch", domain: domain, ofType: CommandLineToolSpec.self)
        self.unifdefSpec = try! workspaceContext.core.specRegistry.getSpec("public.build-task.unifdef", domain: domain, ofType: UnifdefToolSpec.self)
        self.validateEmbeddedBinarySpec = try? workspaceContext.core.specRegistry.getSpec("com.apple.tools.validate-embedded-binary-utility", domain: domain, ofType: ValidateEmbeddedBinaryToolSpec.self)
        self.validateProductSpec = try? workspaceContext.core.specRegistry.getSpec("com.apple.build-tools.platform.validate", domain: domain, ofType: ValidateProductToolSpec.self)
        self.processXCFrameworkLibrarySpec = try! workspaceContext.core.specRegistry.getSpec(ProcessXCFrameworkLibrarySpec.identifier, domain: domain, ofType: ProcessXCFrameworkLibrarySpec.self)
        self.processSDKImportsSpec = try! workspaceContext.core.specRegistry.getSpec(ProcessSDKImportsSpec.identifier, domain: domain, ofType: ProcessSDKImportsSpec.self)
        self.writeFileSpec = try! workspaceContext.core.specRegistry.getSpec("com.apple.build-tools.write-file", domain: domain, ofType: WriteFileSpec.self)
        self._generateEmbedInCodeAccessorSpec = Result { try workspaceContext.core.specRegistry.getSpec(GenerateEmbedInCodeAccessorSpec.identifier, domain: domain, ofType: GenerateEmbedInCodeAccessorSpec.self) }
        self._documentationCompilerSpec = Result { try workspaceContext.core.specRegistry.getSpec("com.apple.compilers.documentation", domain: domain, ofType: CommandLineToolSpec.self) }
        self._tapiSymbolExtractorSpec = Result { try workspaceContext.core.specRegistry.getSpec("com.apple.compilers.documentation.objc-symbol-extract", domain: domain, ofType: TAPISymbolExtractor.self) }
        self._swiftSymbolExtractorSpec = Result { try workspaceContext.core.specRegistry.getSpec("com.apple.compilers.documentation.swift-symbol-extract", domain: domain, ofType: CommandLineToolSpec.self) }
        self._developmentAssetsSpec = Result { try workspaceContext.core.specRegistry.getSpec(ValidateDevelopmentAssets.identifier, domain: domain, ofType: CommandLineToolSpec.self) }
        self._generateAppPlaygroundAssetCatalogSpec = Result { try workspaceContext.core.specRegistry.getSpec(GenerateAppPlaygroundAssetCatalog.identifier, domain: domain, ofType: CommandLineToolSpec.self) }
        self._realityAssetsCompilerSpec = Result { try workspaceContext.core.specRegistry.getSpec("com.apple.build-tasks.compile-rk-assets.xcplugin", domain: domain, ofType: CommandLineToolSpec.self) }

        self.compilationRequirementOutputFileTypes = (SpecRegistry.headerFileTypeIdentifiers + [SpecRegistry.modulemapFileTypeIdentifier]).compactMap { workspaceContext.core.specRegistry.lookupFileType(identifier: $0, domain: domain) }
        self.emitFrontendCommandLines = settings.globalScope.evaluate(BuiltinMacros.EMIT_FRONTEND_COMMAND_LINES)

        self.hasEnabledCASSandbox = settings.globalScope.evaluate(BuiltinMacros.SWIFT_ENABLE_CAS_SANDBOX)

        for diagnostic in settings.diagnostics {
            delegate.emit(diagnostic)
        }

        for diagnostic in settings.targetDiagnostics {
            delegate.emit(configuredTarget.map { .overrideTarget($0) } ?? .default, diagnostic)
        }

        let context = configuredTarget.map { TargetDiagnosticContext.overrideTarget($0) } ?? .default

        // Report any issues detected while we were being constructed.
        for error in settings.errors {
            delegate.error(context, error)
        }
        for warning in settings.warnings {
            delegate.warning(context, warning)
        }
        for note in settings.notes {
            delegate.note(context, note)
        }
    }

    /// The set of all known deployment target macro names, even if the platforms that use those settings are not installed.
    func allDeploymentTargetMacroNames() async -> Set<String> {
        await (clangSpec.discoveredCommandLineToolSpecInfo(self, settings.globalScope, delegate) as? DiscoveredClangToolSpecInfo)?.deploymentTargetEnvironmentVariableNames() ?? []
    }

    /// Make an input path absolute, resolving relative to the current project.
    func makeAbsolute(_ path: Path) -> Path {
        return defaultWorkingDirectory.join(path)
    }

    public func lookupReference(for guid: String) -> Reference? {
        return workspaceContext.workspace.lookupReference(for: guid)
    }

    /// Get the list of source files generated for this target.
    var generatedSourceFiles: [Path] {
        return state.withLock { state in
            assert(state._inDeferredMode)
            return state._generatedSourceFiles
        }
    }

    /// Add a source file generated by this target.
    func addGeneratedSourceFile(_ path: Path) {
        state.withLock { state in
            assert(!state._inDeferredMode)
            state._generatedSourceFiles.append(path)
        }
    }

    /// Get the list of info plist additions generated for this target.
    var generatedInfoPlistContents: [Path] {
        return state.withLock { state in
            assert(state._inDeferredMode)
            return state._generatedInfoPlistContents
        }
    }

    var generatedPrivacyContentFilePaths: Set<Path> {
        return state.withLock { state in
            assert(state._inDeferredMode)
            return state._generatedPrivacyContentFilePaths
        }
    }

    /// Add an info plist addition generated by this target.
    public func addGeneratedInfoPlistContent(_ path: Path) {
        state.withLock { state in
            assert(!state._inDeferredMode)
            state._generatedInfoPlistContents.append(path)
        }
    }

    func addPrivacyContentPlistContent(_ path: Path) {
        state.withLock { state in
            assert(!state._inDeferredMode)
            state._generatedPrivacyContentFilePaths.insert(path)
        }
    }

    /// Get the produced binary path for the given variant, if any.
    func producedBinary(forVariant variant: String) -> Path? {
        return state.withLock { state in
            assert(state._inDeferredMode)
            return state._producedBinaryPaths[variant]
        }
    }

    /// Add a produced binary path for the given variant.
    func addProducedBinary(path: Path, forVariant variant: String) {
        state.withLock { state in
            assert(!state._inDeferredMode)
            assert(state._producedBinaryPaths[variant] == nil || state._producedBinaryPaths[variant] == path)
            state._producedBinaryPaths[variant] = path
        }
    }

    /// Get the produced dSYM path for the given variant, if any.
    func producedDSYM(forVariant variant: String) -> Path? {
        return state.withLock { state in
            assert(state._inDeferredMode)
            return state._producedDSYMPaths[variant]
        }
    }

    /// Add a produced dSYM path for the given variant.
    func addProducedDSYM(path: Path, forVariant variant: String) {
        state.withLock { state in
            assert(!state._inDeferredMode)
            assert(state._producedDSYMPaths[variant] == nil || state._producedDSYMPaths[variant] == path)
            state._producedDSYMPaths[variant] = path
        }
    }

    /// Add a file that was copied.
    func addCopiedPath(src: String, dst: String) {
        state.withLock { state in
            assert(!state._inDeferredMode)
            state._copiedPathMap[dst, default: []].insert(src)
        }
    }

    /// Get the map of the files which will be copied.
    func copiedPathMap() -> [String: Set<String>] {
        return state.withLock { state in
            assert(state._inDeferredMode)
            return state._copiedPathMap
        }
    }

    /// Record the output path of a header copied into the product by the Copy Headers phase.
    func addProducedHeader(path: Path) {
        state.withLock { state in
            assert(!state._inDeferredMode)
            state._producedHeaderPaths.insert(path)
        }
    }

    /// The output paths of headers actually copied into the product.
    func producedHeaderPaths() -> Set<Path> {
        return state.withLock { state in
            assert(state._inDeferredMode)
            return state._producedHeaderPaths
        }
    }

    /// Get the product custom TBD paths.
    func generatedTBDFiles(forVariant variant: String) -> [Path] {
        return state.withLock { state in
            assert(state._inDeferredMode)
            return state._generatedTBDFiles[variant] ?? []
        }
    }

    /// Add a produced binary path for the given variant.
    func addGeneratedTBDFile(_ path: Path, forVariant variant: String) {
        state.withLock { state in
            assert(!state._inDeferredMode)
            state._generatedTBDFiles[variant, default: []].append(path)
        }
    }

    /// Get the product generated Swift Objective-C interface header files.
    func generatedSwiftObjectiveCHeaderFiles() -> [String: Path] {
        return state.withLock { state in
            //assert(state._inDeferredMode)
            return state._generatedSwiftObjectiveCHeaderFiles
        }
    }

    /// Add a generated Swift Objective-C interface header file.
    func addGeneratedSwiftObjectiveCHeaderFile(_ path: Path, architecture: String) {
        state.withLock { state in
            assert(!state._inDeferredMode)
            state._generatedSwiftObjectiveCHeaderFiles[architecture] = path
        }
    }

    /// Get the product generated Swift Objective-C interface header files.
    public func generatedSwiftConstMetadataFiles() -> [String: [Path]] {
        return state.withLock { state in
            assert(state._inDeferredMode)
            return state._generatedGeneratedSwiftConstMetadataFiles
        }
    }

    /// Add a generated Swift supplementary const metadata file.
    func addGeneratedSwiftConstMetadataFile(_ path: Path, architecture: String) {
        state.withLock { state in
            assert(!state._inDeferredMode)
            if state._generatedGeneratedSwiftConstMetadataFiles[architecture] != nil {
                state._generatedGeneratedSwiftConstMetadataFiles[architecture]?.append(path)
            } else {
                state._generatedGeneratedSwiftConstMetadataFiles[architecture] = [path]
            }
        }
    }

    /// Virtual output nodes for shell script build phases that don't have any declared outputs.
    func shellScriptVirtualOutputs() -> [PlannedVirtualNode] {
        return state.withLock { state in
            assert(state._inDeferredMode)
            return state._shellScriptVirtualOutputs
        }
    }

    func addShellScriptVirtualOutput(_ virtualOutput: PlannedVirtualNode) {
        state.withLock { state in
            assert(!state._inDeferredMode)
            state._shellScriptVirtualOutputs.append(virtualOutput)
        }
    }

    /// The outputs of the tasks for this target prior to deferred task production.
    var outputsOfMainTaskProducers: [any PlannedNode] {
        get {
            state.withLock { state in
                assert(state._inDeferredMode)
                return state._outputsOfMainTaskProducers
            }
        }
        set {
            state.withLock { state in
                assert(!state._inDeferredMode)
                state._outputsOfMainTaskProducers = newValue
            }
        }
    }

    var taskValidationContext: (any TaskValidationContext)? {
        get {
            state.withLock { state in
                assert(state._inDeferredMode)
                return state._taskValidationContext
            }
        }
        set {
            state.withLock { state in
                assert(!state._inDeferredMode)
                state._taskValidationContext = newValue
            }
        }
    }

    /// Useful for breaking retain cycles after being done with deferred producers.
    public func clearTaskValidationContext() {
        state.withLock { state in
            assert(state._inDeferredMode)
            state._taskValidationContext = nil
        }
    }

    /// Add a deferred task production block.
    public func addDeferredProducer(_ body: @escaping () async -> [any PlannedTask]) {
        state.withLock { state in
            assert(!state._inDeferredMode)
            state._deferredProducers.append(body)
        }
    }

    /// Take the list of deferred producers.
    ///
    /// We model this as a "take" operation to ensure that any potential reference cycles through the producers are automatically discarded.
    func takeDeferredProducers() -> [() async -> [any PlannedTask]] {
        return state.withLock { state in
            assert(!state._inDeferredMode)
            state._inDeferredMode = true
            let result = state._deferredProducers
            state._deferredProducers.removeAll()
            return result
        }
    }

    /// Adds an additional codesign input that needs to be tracked.
    /// - parameter alwaysAdd: Skips the check for the input path existing on disk. This is defaulted to `false`.
    func addAdditionalCodeSignInput(_ path: Path, scope: MacroEvaluationScope, alwaysAdd: Bool = false) {
        // This API should only be used during the `planning` phase.
        assert(phase == .planning)

        // A feature guard to provide a fallback mechanism, primarily to alleviate risk.
        guard scope.evaluate(BuiltinMacros.ENABLE_ADDITIONAL_CODESIGN_INPUT_TRACKING) else { return }

        // This is a bit unfortunate, but to prevent workspace diagnostic issues downstream, silently ignore any missing items, it's necessary to allow callers to ignore files that do not actually exist on disk.
        let exists = fs.exists(path)

        state.withLock { state in
            assert(!state._inDeferredMode)
            if alwaysAdd || exists {
                state._additionalCodeSignInputs.append(path)
            }
        }
    }

    /// Adds all of the appropriate build files as additional codesign inputs.
    func addAdditionalCodeSignInputs(_ buildFiles: [BuildFile], _ context: TaskProducerContext) {
        for buildFile in buildFiles {
            // A failure to resolve the build file reference is primarily when a file is being referenced that does not actually exist. There's not need to track that error here.
            if let (ref, path, _) = try? context.resolveBuildFileReference(buildFile) {
                // If the reference is coming from a product, we always add file to the signing input.
                let alwaysAdd = ref is ProductReference
                context.addAdditionalCodeSignInput(path, scope: context.settings.globalScope, alwaysAdd: alwaysAdd)
            }
        }
    }

    public func discoveredCommandLineToolSpecInfo(_ delegate: any CoreClientTargetDiagnosticProducingDelegate, _ toolName: String, _ path: Path, _ process: @Sendable (_ contents: Data) async throws -> any DiscoveredCommandLineToolSpecInfo) async throws -> any DiscoveredCommandLineToolSpecInfo {
        try await workspaceContext.discoveredCommandLineToolSpecInfoCache.run(delegate, toolName, path, process)
    }

    public func discoveredCommandLineToolSpecInfo(_ delegate: any CoreClientTargetDiagnosticProducingDelegate, _ toolName: String?, _ commandLine: [String], _ process: @Sendable (_ processResult: Processes.ExecutionResult) async throws -> any DiscoveredCommandLineToolSpecInfo) async throws -> any DiscoveredCommandLineToolSpecInfo {
        try await workspaceContext.discoveredCommandLineToolSpecInfoCache.run(delegate, toolName, commandLine, process)
    }

    public func shouldUseSDKStatCache() async -> Bool {
        guard UserDefaults.enableSDKStatCaching else { return false }
        if settings.globalScope.evaluate(BuiltinMacros.INDEX_ENABLE_BUILD_ARENA) {
            return false
        }
        guard !Set(settings.globalScope.evaluate(BuiltinMacros.BUILD_COMPONENTS)).intersection(["build", "api"]).isEmpty else { return false }
        // clang-stat-cache will currently treat the fs as case-insensitive if `taskpolicy -x` was used to force case-sensitivity.
        guard !ProcessInfo.processInfo.isRunningUnderFilesystemCaseSensitivityIOPolicy else { return false }
        guard let sdk, !localFS.isOnPotentiallyRemoteFileSystem(sdk.path) else { return false }
        guard settings.globalScope.evaluate(BuiltinMacros.SDK_STAT_CACHE_ENABLE) else { return false }
        guard let clangInfo = await clangSpec.discoveredCommandLineToolSpecInfo(self, settings.globalScope, delegate) as? DiscoveredClangToolSpecInfo, clangInfo.toolFeatures.has(.vfsstatcache) else { return false }
        guard let standardTarget = configuredTarget?.target as? StandardTarget, let sourcesBuildPhase = standardTarget.sourcesBuildPhase, !sourcesBuildPhase.buildFiles.isEmpty else { return false }

        return true
    }

    /// Retrieves a read-only view of the additional codesign inputs. This returns a sorted array for stability reasons.
    var additionalCodeSignInputs: OrderedSet<Path> {
        // The data from this collection should only be used after the planning phase has been completed. Doing so before can lead to incorrect assumptions due to the un-ordered nature of task producers.
        assert(phase == .taskGeneration)
        return state.withLock { state in
            return state._additionalCodeSignInputs
        }
    }

    // FIXME: <rdar://problem/30298464> This is something of a hack.  Uses in the ProductPostprocessingTaskProducer say this should be expressed instead on a check against task validation criteria of the product.
    //
    /// Returns whether the product of the target is going to be produced.
    ///
    /// Presently wrapped products are considered to always be produced.  Standalone binary products are produced only if they will produce a binary.
    func willProduceProduct(_ scope: MacroEvaluationScope? = nil) -> Bool {
        // Non-standalone (i.e., wrapped) product types always produce a product.
        guard settings.productType is StandaloneExecutableProductTypeSpec else {
            return true
        }

        let scope = scope ?? settings.globalScope

        assert(scope.values(for: BuiltinMacros.variantCondition) == nil, "calls to willProduceProduct must NOT be done in a variant scope")
        assert(scope.values(for: BuiltinMacros.archCondition) == nil, "calls to willProduceProduct must NOT be done in an arch scope")

        return scope.evaluate(BuiltinMacros.BUILD_VARIANTS).contains(where: { variant in willProduceBinary(scope.subscope(binding: BuiltinMacros.variantCondition, to: variant)) })
    }

    /// Returns whether a binary will be produced for the product.
    ///
    /// A wrapped product will always produce a product, but it may or may not produce a binary depending on whether there are sources included in the target and other factors.  This can affect some post-processing steps like codesigning.
    func willProduceBinary(_ scope: MacroEvaluationScope, forArch: Bool = false) -> Bool {
        assert(scope.values(for: BuiltinMacros.variantCondition) != nil, "calls to willProduceBinary must be done in a variant scope")
        assert((scope.values(for: BuiltinMacros.archCondition) != nil) == forArch)

        if !forArch {
            if !scope.evaluate(BuiltinMacros.PRODUCT_TYPE_HAS_STUB_BINARY), let configuredTarget, let outputs = globalProductPlan.plannedProductOutputs[configuredTarget] {
                let product = scope.evaluate(BuiltinMacros.TARGET_BUILD_DIR).join(scope.evaluate(BuiltinMacros.EXECUTABLE_PATH))
                if outputs.contains(product) { return true }
                guard scope.evaluate(BuiltinMacros.MACH_O_TYPE) == "objectlib" else { return false }
                return outputs.contains(product.join("args.resp")) || scope.evaluate(BuiltinMacros.SLICES).contains { slice in
                    outputs.contains(product.join(slice)) || outputs.contains(product.join(slice).join("args.resp"))
                }
            }
            let triples = triplesForStrings(scope.evaluate(BuiltinMacros.TARGET_TRIPLES_BASE)) {
                self.error("Internal error: \($0) for TARGET_TRIPLES_BASE in TaskProducerContext.willProduceBinary().")
            }
            return triples.contains(where: { triple in
                willProduceBinary(scope.subscope(bindingTriple: triple), forArch: true)
            })
        }

        // If we're copying a stub binary for this target, then we have a binary.
        guard !scope.evaluate(BuiltinMacros.PRODUCT_TYPE_HAS_STUB_BINARY) else {
            return true
        }

        // If this target has no valid target triples, then it won't produce a binary because no files will be compiled.
        guard !scope.evaluate(BuiltinMacros.TARGET_TRIPLES).isEmpty else {
            return false
        }

        // Otherwise, we are producing a binary if we have a Sources build phase and either that phase is not empty or we're generating a versioning stub file.
        guard let configuredTarget, let target = configuredTarget.target as? SWBCore.BuildPhaseTarget,
            let sourcesBuildPhase = target.sourcesBuildPhase else {
            return false
        }

        // Merging linked libraries produces a binary even with no object files in this variant.
        if scope.evaluate(BuiltinMacros.MERGE_LINKED_LIBRARIES), scope.evaluate(BuiltinMacros.BUILD_COMPONENTS).contains("build") {
            return true
        }

        // If this target is generating a prelinked object file, then we assume it will produce a binary.
        // FIXME: This is nasty.  See SourcesTaskProducer.generateTasks() for handling of GENERATE_PRELINK_OBJECT_FILE.
        guard !scope.evaluate(BuiltinMacros.GENERATE_PRELINK_OBJECT_FILE) else {
            return true
        }

        let context = BuildFilesProcessingContext(scope)

        if hasObjectProducingSources(sourcesBuildPhase, scope: scope, filters: context, rules: buildRuleSet) {
            return true
        }

        // The link and per-variant postprocessing must agree on which inputs exist.
        let assembling = scope.evaluate(BuiltinMacros.MACH_O_TYPE) == "objectlib"
        return linkInputs(context, scope: scope).contains { item in
            let resolver: any BuildFileResolution = item.owner ?? self
            guard let type = resolver.linkedFileType(item.file) else { return false }
            if type.conformsTo(identifier: "compiled.mach-o.objfile") { return true }
            guard !assembling else { return false }
            if type.conformsTo(identifier: "compiled.object-library") { return true }
            guard settings.project?.isPackage == true else { return false }
            if type.conformsTo(identifier: "archive.ar") { return true }
            if type.conformsTo(identifier: "wrapper.framework"), case .targetProduct = item.file.buildableItem,
               let resolved: (reference: Reference, settings: Settings, absolutePath: Path, fileType: FileTypeSpec) = try? resolver.resolveBuildFileReference(item.file),
               resolved.settings.project !== settings.project {
                return resolved.settings.globalScope.evaluate(BuiltinMacros.MACH_O_TYPE) == "staticlib"
            }
            if type.conformsTo(identifier: "wrapper.xcframework"),
               let path = try? resolver.resolveBuildFileReference(item.file).absolutePath,
               let configuration = globalProductPlan.xcframeworkContext.copyConfiguration(xcframeworkPath: path, target: configuredTarget) {
                return XCFramework.LibraryType(fileExtension: configuration.libraryPath.fileExtension) == .staticLibrary
            }
            guard type.conformsTo(identifier: "wrapper.artifactbundle"),
                  let path = try? resolver.resolveBuildFileReference(item.file).absolutePath,
                  let metadata = try? globalProductPlan.artifactBundleMetadataCache.getOrInsert(path, { try ArtifactBundleMetadata.parse(at: path, fileSystem: self.fs) }) else { return false }
            return metadata.artifacts.values.contains { artifact in
                artifact.type == .staticLibrary && artifact.variants.contains { $0.matches(scope) }
            }
        }
    }

    public func availableMatchingArchitecturesInStubBinary(at stubBinary: Path, requestedArchs: [String]) async -> [String] {
        let stubArchs: Set<String>
        let stubPlatformNames: [String]
        do {
            let stubInfo = try globalProductPlan.planRequest.buildRequestContext.getCachedMachOInfo(at: stubBinary)
            stubArchs = stubInfo.architectures
            stubPlatformNames = stubInfo.platforms.compactMap { lookupPlatformNames(platform: $0).only }
        } catch {
            delegate.error("unable to create tasks to copy stub binary: can't determine architectures of binary: \(stubBinary.str): \(error)")
            return []
        }
        var archsToExtract: Set<String> = []
        for arch in requestedArchs {
            if stubArchs.contains(arch) {
                archsToExtract.insert(arch)
            } else {
                let compatibilityArchs: [String] = stubPlatformNames.flatMap { platformName in
                    (workspaceContext.core.specRegistry.getSpec(arch, domain: platformName) as? ArchitectureSpec)?.compatibilityArchs ?? []
                }
                if let compatibleArch = compatibilityArchs.first(where: { stubArchs.contains($0) }) {
                    archsToExtract.insert(compatibleArch)
                } else {
                    delegate.warning("stub binary at '\(stubBinary.str)' does not contain a slice for '\(arch)' or a compatible architecture. Stub architectures: \(stubArchs.joined(separator: ", ")). Compatibility architectures for \(arch): \(compatibilityArchs.joined(separator: ", "))")
                }
            }
        }
        return archsToExtract.sorted()
    }

    /// Returns true if we should emit errors when there are tasks that delay eager compilation.
    func requiresEagerCompilation(_ scope: MacroEvaluationScope) -> Bool {
        return scope.evaluate(BuiltinMacros.EAGER_COMPILATION_REQUIRE)
    }

    /// Returns true if we should emit errors when there are tasks that delay eager linking.
    func requiresEagerLinking(_ scope: MacroEvaluationScope) -> Bool {
        return scope.evaluate(BuiltinMacros.EAGER_LINKING_REQUIRE)
    }

    // MARK: Delegate Forwarding

    package func createNode(_ path: Path) -> PlannedPathNode {
        return delegate.createNode(absolutePath: makeAbsolute(path))
    }

    package func createDirectoryTreeNode(_ path: Path, excluding: [String]) -> PlannedDirectoryTreeNode {
        return delegate.createDirectoryTreeNode(absolutePath: path, excluding: excluding)
    }

    package func createVirtualNode(_ name: String) -> PlannedVirtualNode {
        return delegate.createVirtualNode(name)
    }

    package func createBuildDirectoryNode(absolutePath path: Path) -> PlannedPathNode {
        return delegate.createBuildDirectoryNode(absolutePath: path)
    }

    func createGateTask(_ inputs: [any PlannedNode] = [], output: any PlannedNode, name: String? = nil, mustPrecede: [any PlannedTask] = [], taskConfiguration: (inout PlannedTaskBuilder) -> Void = { _ in }) -> any PlannedTask {
        return delegate.createGateTask(inputs, output: output, name: name ?? output.name, mustPrecede: mustPrecede, taskConfiguration: taskConfiguration)
    }

    func createTask(_ options: TaskOrderingOptions = [], _ builder: inout PlannedTaskBuilder) -> any PlannedTask {
        return delegate.createTask(&builder)
    }

    var phaseEndTasks: [any PlannedTask] = []
    func createPhaseEndTask(inputs: [any PlannedNode], output: any PlannedNode, mustPrecede: [any PlannedTask]) -> any PlannedTask {
        let task = createGateTask(inputs, output: output, mustPrecede: mustPrecede)
        // FIXME: This is a rather gross way to collect all of these tasks, just so they can be added via the "TargetOrderTaskProducer".
        phaseEndTasks.append(task)
        return task
    }

    func recordAttachment(contents: ByteString) -> Path {
        return delegate.recordAttachment(contents: contents)
    }

    /// Report a note from task construction.
    public func note(_ message: String, location: Diagnostic.Location = .unknown, component: Component = .default) {
        if let configuredTarget {
            delegate.note(.overrideTarget(configuredTarget), message, location: location, component: component)
        } else {
            delegate.note(message, location: location, component: component)
        }
    }

    /// Report a warning from task construction.
    public func warning(_ message: String, location: Diagnostic.Location = .unknown, component: Component = .default) {
        if let configuredTarget {
            delegate.warning(.overrideTarget(configuredTarget), message, location: location, component: component)
        } else {
            delegate.warning(message, location: location, component: component)
        }
    }

    /// Report an error from task construction.
    public func error(_ message: String, location: Diagnostic.Location = .unknown, component: Component = .default) {
        if let configuredTarget {
            delegate.error(.overrideTarget(configuredTarget), message, location: location, component: component)
        } else {
            delegate.error(message, location: location, component: component)
        }
    }

    /// Report a remark from task construction.
    public func remark(_ message: String, location: Diagnostic.Location = .unknown, component: Component = .default) {
        if let configuredTarget {
            delegate.remark(.overrideTarget(configuredTarget), message, location: location, component: component)
        } else {
            delegate.remark(message, location: location, component: component)
        }
    }

    /// Report a diagnostic from task construction.
    func emit(_ kind: Diagnostic.Behavior, _ message: String, location: Diagnostic.Location = .unknown, component: Component = .default) {
        switch kind {
        case .error:
            error(message, location: location, component: component)
        case .warning:
            warning(message, location: location, component: component)
        case .note:
            note(message, location: location, component: component)
        case .remark:
            remark(message, location: location, component: component)
        case .ignored:
            break
        }
    }

    /// Report a diagnostic from task construction.
    private func emit(data: DiagnosticData, behavior: Diagnostic.Behavior, location: Diagnostic.Location = .unknown) {
        delegate.emit(Diagnostic(behavior: behavior, location: location, data: data))
    }

    /// Report an error that is caused by a missing package product.
    func missingPackageProduct(_ packageName: String, _ buildFile: BuildFile, _ buildPhase: BuildPhase) {
        error("Missing package product '\(packageName)'",
            location: .buildFile(buildFileGUID: buildFile.guid, buildPhaseGUID: buildPhase.guid, targetGUID: configuredTarget?.target.guid ?? ""),
            component: .packageResolution)
    }

    func missingNamedReference(_ name: String, _ buildFile: BuildFile, _ buildPhase: BuildPhase) {
        // TODO: Semantic build file locations end up going to the General tab in Xcode, but here we have our first use case where we ALWAYS want it to go to the Build Phases tab.
        // Will need to figure out a way to abstract this into the diagnostics model which doesn't directly map to Xcode's UI. Perhaps an `exact` flag?
        error("This \(buildPhase.name) build phase contains a reference to a missing file '\(name)'.",
            location: .buildFile(buildFileGUID: buildFile.guid, buildPhaseGUID: buildPhase.guid, targetGUID: configuredTarget?.target.guid ?? ""),
            component: .targetIntegrity)
    }

    func emitFileExclusionDiagnostic(_ exclusionReason: BuildFileExclusionReason, _ context: any BuildFileFilteringContext, _ path: Path, _ platformFilters: Set<PlatformFilter>, _ buildConfigurationFilters: Set<BuildConfigurationFilter>, _ buildFileLocation: Diagnostic.Location?) {
        guard workspaceContext.userPreferences.enableDebugActivityLogs else {
            return
        }

        switch exclusionReason {
        case .platformFilter:
            let filterString = platformFilters.sorted().map(\.comparisonString).joined(separator: ", ").nilIfEmpty ?? "<none>"
            let currentFilterString = context.currentPlatformFilter?.comparisonString.nilIfEmpty ?? "<none>"
            self.emit(.note, "Skipping '\(path.str)' because its platform filter (\(filterString)) does not match the platform filter of the current context (\(currentFilterString)).", location: buildFileLocation ?? .unknown)
        case .buildConfigurationFilter:
            let filterString = buildConfigurationFilters.sorted().map(\.buildConfiguration).joined(separator: ", ").nilIfEmpty ?? "<none>"
            let currentFilterString = context.currentBuildConfigurationFilter?.buildConfiguration.nilIfEmpty ?? "<none>"
            self.emit(.note, "Skipping '\(path.str)' because its build configuration filter (\(filterString)) does not match the build configuration filter of the current context (\(currentFilterString)).", location: buildFileLocation ?? .unknown)
        case let .patternLists(excludePattern):
            let excl = context.excludedSourceFileNames.joined(separator: " ")
            let incl = context.includedSourceFileNames.joined(separator: " ")
            self.delegate.emit(configuredTarget.map { .overrideTarget($0) } ?? .default, Diagnostic(behavior: .note, location: buildFileLocation ?? .unknown, data: DiagnosticData("Skipping '\(path.str)' because it is excluded by EXCLUDED_SOURCE_FILE_NAMES pattern: \(excludePattern)"), childDiagnostics: [
                Diagnostic(behavior: .note, location: .buildSetting(name: BuiltinMacros.EXCLUDED_SOURCE_FILE_NAMES.name), data: DiagnosticData("EXCLUDED_SOURCE_FILE_NAMES: \(excl)")),
                Diagnostic(behavior: .note, location: .buildSetting(name: BuiltinMacros.INCLUDED_SOURCE_FILE_NAMES.name), data: DiagnosticData("INCLUDED_SOURCE_FILE_NAMES: \(incl)")),
            ]))
        }
    }

    package var allOnDemandResourcesAssetPacks: [ODRAssetPackInfo] {
        return state.withLock { state in Array(state.onDemandResourcesAssetPacks.values) }
    }

    public func onDemandResourcesAssetPack(for tags: ODRTagSet) -> ODRAssetPackInfo? {
        guard onDemandResourcesEnabled else { return nil }
        if let r = (state.withLock { state in state.onDemandResourcesAssetPacks[tags] }) { return r }
        let maxPriority = tags.lazy.compactMap { self.onDemandResourcesAssetTagPriority(tag: $0) }.max()

        let productBundleIdentifier = settings.globalScope.evaluate(BuiltinMacros.PRODUCT_BUNDLE_IDENTIFIER)
        guard !productBundleIdentifier.isEmpty else {
            self.error("On-Demand Resources is enabled (ENABLE_ON_DEMAND_RESOURCES = YES), but the PRODUCT_BUNDLE_IDENTIFIER build setting is empty", location: .buildSetting(BuiltinMacros.PRODUCT_BUNDLE_IDENTIFIER))
            return nil
        }

        let info = ODRAssetPackInfo(tags: tags, priority: maxPriority, productBundleIdentifier: productBundleIdentifier, settings.globalScope)
        state.withLock { state in state.onDemandResourcesAssetPacks[tags] = info }
        return info
    }

    public func onDemandResourcesAssetPack(for group: FileToBuildGroup) -> ODRAssetPackInfo? {
        guard onDemandResourcesEnabled else { return nil }
        let tags = Set(group.files.flatMap { $0.buildFile?.assetTags ?? Set() })
        guard !tags.isEmpty else { return nil }
        return onDemandResourcesAssetPack(for: tags)
    }

    package func didProduceAssetPackSubPath(_ assetPack: ODRAssetPackInfo, _ subPath: String) {
        _ = state.withLock { state in state.onDemandResourcesAssetPackSubPaths[assetPack.identifier, default: Set()].insert(subPath) }
    }

    package var allOnDemandResourcesAssetPackSubPaths: [String: Set<String>] {
        return state.withLock { state in state.onDemandResourcesAssetPackSubPaths }
    }

    private func onDemandResourcesAssetTagPriority(tag: String) -> Double? {
        if onDemandResourcesInitialInstallTags.contains(tag) {
            return 1.0
        }
        else if let index = onDemandResourcesPrefetchOrder.firstIndex(of: tag) {
            let count = onDemandResourcesPrefetchOrder.count
            if count == 1 {
                return 0.5
            }
            else {
                return (Double(count - 1 - index) / Double(count - 1)) * 0.9 + 0.05
            }
        }

        return nil
    }
}

public final class TargetTaskProducerContext: TaskProducerContext {
    private let targetTaskInfo: TargetGateNodes

    /// A path node representing the tasks necessary to 'prepare-for-index' a target, before any compilation can occur.
    /// This is only set for an index build.
    var preparedForIndexPreCompilationNode: (any PlannedNode)? { targetTaskInfo.preparedForIndexPreCompilationNode }

    public override var casSandboxDependenciesNode: PlannedPathNode? { targetTaskInfo.casSandboxDependenciesNode }

    var casSandboxOutputsNode: PlannedPathNode? { targetTaskInfo.casSandboxOutputsNode }

    public override var casSandboxObjCOutputsNode: PlannedPathNode? { targetTaskInfo.casSandboxObjCOutputsNode }

    /// A virtual node representing that a target will be code signing its product in a later task.
    var willSignNode: any PlannedNode { targetTaskInfo.willSignNode }

    /// The target end task gate.
    let targetEndTask: any PlannedTask

    /// A task gate for when dependent targets can start building sources.
    ///
    /// This will ensure that headers and module maps are in place, and that any shell scripts in the target have been run. Targets that depend on this target should be able to start compiling sources once this task is complete.
    ///
    /// Worst case scenario, compilation tasks will wait for the end of previous targets like other tasks.
    let modulesReadyTask: any PlannedTask

    /// A task gate for when dependent targets can start linking against this target.
    ///
    /// This will ensure that either the
    let linkerInputsReadyTask: any PlannedTask

    /// A task gate for when dependent targets can start scanning.
    let scanInputsReadyTask: any PlannedTask

    /// A task gate from the target's start node to its unsigned-product-ready node.  Tasks which produce the substantive content of the product should be ordered before this task.
    let unsignedProductReadyTask: any PlannedTask

    /// A task gate from the target's unsigned-product-ready node to its will-sign node.  Task which need to run after the target is ready but before it is signed (or other mutating tasks which edit the unsigned product) should be ordered before this task.  In particular, targets which embed their content inside this target's product - such as tests hosted in an app - should be ordered before this node.
    let willSignTask: any PlannedTask

    /// Create the context for producing tasks within a particular target.
    ///
    /// - parameter configuredTarget: The target the context is for.
    /// - parameter workspaceContext: The containing workspace and context.
    /// - parameter targetTaskInfo: The high-level target task information.
    /// - parameter globalProductPlan: The high-level global build information.
    /// - parameter delegate: The delegate to use for task construction.
    init(configuredTarget: ConfiguredTarget, workspaceContext: WorkspaceContext, targetTaskInfo: TargetGateNodes, globalProductPlan: GlobalProductPlan, delegate: any TaskPlanningDelegate) {
        self.targetTaskInfo = targetTaskInfo

        // Create the target end gate task, which connects the target's start node to its end node.
        // The target's start gate task is created in TargetOrderTaskProducer.createTargetBeginTask().
        self.targetEndTask = delegate.createGateTask([targetTaskInfo.startNode], output: targetTaskInfo.endNode, name: targetTaskInfo.endNode.name, mustPrecede: []) {
            $0.forTarget = configuredTarget
            $0.makeGate()
        }

        // Create the modules-ready gate task.  It depends on the start-compiling node because tasks which block compilation also block modules being ready.
        self.modulesReadyTask = delegate.createGateTask([targetTaskInfo.startCompilingNode], output: targetTaskInfo.modulesReadyNode, name: targetTaskInfo.modulesReadyNode.name, mustPrecede: []) {
            $0.forTarget = configuredTarget
            $0.makeGate()
        }

        // Package products have no link task of their own; they pass through their dependencies' linker readiness.
        let linkerInputsReadyInput = configuredTarget.target is PackageProductTarget ? targetTaskInfo.startLinkingNode : targetTaskInfo.startCompilingNode
        self.linkerInputsReadyTask = delegate.createGateTask([linkerInputsReadyInput], output: targetTaskInfo.linkerInputsReadyNode, name: targetTaskInfo.linkerInputsReadyNode.name, mustPrecede: []) {
            $0.forTarget = configuredTarget
            $0.makeGate()
        }

        self.scanInputsReadyTask = delegate.createGateTask([targetTaskInfo.startNode], output: targetTaskInfo.scanInputsReadyNode, name: targetTaskInfo.scanInputsReadyNode.name, mustPrecede: []) {
            $0.forTarget = configuredTarget
            $0.makeGate()
        }

        // Create the unsigned-product-ready gate task.
        self.unsignedProductReadyTask = delegate.createGateTask([targetTaskInfo.startCompilingNode], output: targetTaskInfo.unsignedProductReadyNode, name: targetTaskInfo.unsignedProductReadyNode.name, mustPrecede: []) {
            $0.forTarget = configuredTarget
            $0.makeGate()
        }

        // Create the will-sign gate task.
        // This depends on the unsigned-products-ready node, and also on the end nodes of all the targets whose products this target is hosting.
        let willSignTaskInputs = [targetTaskInfo.unsignedProductReadyNode] + (globalProductPlan.hostedTargetsForTargets[configuredTarget]?.compactMap({ globalProductPlan.targetGateNodes[$0]?.endNode }) ?? [])
        self.willSignTask = delegate.createGateTask(willSignTaskInputs, output: targetTaskInfo.willSignNode, name: targetTaskInfo.willSignNode.name, mustPrecede: []) {
            $0.forTarget = configuredTarget
            $0.makeGate()
        }

        // Report any configuration issues detected in the target.
        for error in configuredTarget.target.errors {
            delegate.error(.overrideTarget(configuredTarget), error)
        }

        for warning in configuredTarget.target.warnings {
            delegate.warning(.overrideTarget(configuredTarget), warning)
        }

        super.init(configuredTarget: configuredTarget, workspaceContext: workspaceContext, globalProductPlan: globalProductPlan, delegate: delegate)
    }

    private func additionalInputsForGateTask(output: any PlannedNode) -> [any PlannedNode] {
        var inputs = [any PlannedNode]()
        if output !== targetTaskInfo.startCompilingNode && output !== targetTaskInfo.startImmediateNode && output !== targetTaskInfo.startLinkingNode {
            inputs.append(targetTaskInfo.startCompilingNode)
        }
        return inputs
    }

    /// Returns a list of nodes which will be added to the inputs to a task created by this `TaskProducer` to enforce dependencies.  This is where input dependencies for eager compilation are computed.
    private func additionalInputsForTask(options: TaskOrderingOptions) -> [any PlannedNode] {
        var inputs = [any PlannedNode]()

        if options.contains(.immediate) {
            // If using eager compilation, then tasks marked 'immediate' only depend on the start-immediate node for the target.
            inputs.append(targetTaskInfo.startImmediateNode)
        } else if options.contains(.compilation) {
            // If using eager compilation, then tasks marked 'compilation' depend on the start-compiling node for the target.
            inputs.append(targetTaskInfo.startCompilingNode)

            inputs.append(delegate.createVirtualNode("WorkspaceHeaderMapVFSFilesWritten"))
        } else if options.contains(.linking) {
            inputs.append(targetTaskInfo.startLinkingNode)
        } else if options.contains(.scanning) {
            inputs.append(targetTaskInfo.startScanningNode)
        } else {
            // Tasks not marked either 'immediate', 'compilation', or 'linking' always depend on the target-start node.
            inputs.append(targetTaskInfo.startNode)
        }

        return inputs
    }

    /// Returns a list of tasks which tasks created by this `TaskProducer` will be ordered before to enforce dependencies.  This is where output orderings for eager compilation are computed.
    private func additionalMustPrecedeTasksForTask(options: TaskOrderingOptions) -> [any PlannedTask] {
        var mustPrecede = [any PlannedTask]()

        // If using eager compilation, then tasks marked 'compilationRequirement' will be ordered before the modules-ready task for the target, so the target's own compilation tasks, as well as compilation tasks of downstream targets, must wait for it them to finish.
        if options.contains(.compilationRequirement) {
            mustPrecede.append(modulesReadyTask)
        }
        // If using eager linking, then tasks marked 'linkingRequirement' will be ordered before the linker-inputs-ready task.
        if options.contains(.linkingRequirement) {
            mustPrecede.append(linkerInputsReadyTask)
        }

        // Tasks marked as 'scanning' need to follow upstream scanning and modules ready
        if options.contains(.scanning) {
            mustPrecede.append(scanInputsReadyTask)
            mustPrecede.append(modulesReadyTask)
        }

        // Tasks are ordered before the target-end task unless they opt out of it.
        if !options.contains(.excludedFromTargetEnd) {
            mustPrecede.append(targetEndTask)
        }
        // Tasks which contribute to the unsigned product are ordered before the unsigned-product-ready task.
        if options.contains(.unsignedProductRequirement) {
            mustPrecede.append(unsignedProductReadyTask)
        }

        if options.contains(.compilationRequirement) {
            mustPrecede += preparedForIndexModuleContentTasks
        }

        return mustPrecede
    }

    override func createGateTask(_ inputs: [any PlannedNode] = [], output: any PlannedNode, name: String? = nil, mustPrecede: [any PlannedTask] = [], taskConfiguration: (inout PlannedTaskBuilder) -> Void = { _ in }) -> any PlannedTask {
        return delegate.createGateTask(inputs + additionalInputsForGateTask(output: output), output: output, name: name ?? output.name, mustPrecede: mustPrecede, taskConfiguration: taskConfiguration)
    }

    override func createTask(_ options: TaskOrderingOptions = [], _ builder: inout PlannedTaskBuilder) -> any PlannedTask {
        if let target = configuredTarget, globalProductPlan.targetsRequiredToBuildForIndexing.contains(target) {
            builder.preparesForIndexing = true
        }
        builder.inputs.append(contentsOf: additionalInputsForTask(options: options))
        builder.mustPrecede.append(contentsOf: additionalMustPrecedeTasksForTask(options: options))
        return delegate.createTask(&builder)
    }
}

/// `TaskProducerContext` uses reference hashing and equality semantics.
extension TaskProducerContext: Hashable {
    public func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }

    public static func ==(lhs: TaskProducerContext, rhs: TaskProducerContext) -> Bool {
        return lhs === rhs
    }
}

extension TaskProducerContext: CommandProducer {
    /// Returns a set of platform names (suitable for use as a domain for looking up up specifications) for the given build platform.
    public func lookupPlatformNames(platform: BuildVersion.Platform) -> Set<String> {
        workspaceContext.core.lookupPlatformNames(platform: platform)
    }

    /// Returns a `PlatformInfoProvider`, if one can be found, for the given build platform, by finding the appropriate SDK and locating the variant in the SDK which matches the build platform.
    /// - remark: The returned object will *not* contain information suitable for use as a domain for looking up specifications.
    public func lookupPlatformInfo(platform: BuildVersion.Platform) -> (any PlatformInfoProvider)? {
        workspaceContext.core.lookupPlatformInfo(platform: platform)
    }

    public var preferredArch: String? {
        return settings.preferredArch
    }

    public var productType: ProductTypeSpec? {
        return settings.productType
    }

    public var sdk: SDK? {
        return settings.sdk
    }

    public var sdkInputsSignature: String {
        cachedSDKInputsSignature.getValue(self)
    }

    public var sdkVariant: SDKVariant? {
        return settings.sdkVariant
    }

    public var platform: SWBCore.Platform? {
        return settings.platform
    }

    public var toolchains: [Toolchain] {
        return settings.toolchains
    }

    public var sparseSDKs: [SDK] {
        return settings.sparseSDKs
    }

    public func tripleForString(_ tripleString: String) throws -> LLVMTriple {
        return try settings.tripleForString(tripleString)
    }

    public var executableSearchPaths: StackedSearchPath {
        return settings.executableSearchPaths
    }

    public var moduleInfo: ModuleInfo? {
        return globalProductPlan.getModuleInfo(configuredTarget!)
    }

    public var ipiClangModuleNames: [String] {
        guard let configuredTarget else { return [] }
        return globalProductPlan.ipiClangModuleNamesByTarget[configuredTarget] ?? []
    }

    public var dynamicallyBuildingTargetGuids: Set<String> {
        globalProductPlan.dynamicallyBuildingTargetGuids
    }

    public var userPreferences: UserPreferences {
        workspaceContext.userPreferences
    }

    public var hostOperatingSystem: OperatingSystem {
        workspaceContext.core.hostOperatingSystem
    }

    public var needsVFS: Bool {
        return globalProductPlan.needsVFS
    }

    public var generateAssemblyCommands: Bool {
        if case .generateAssemblyCode = globalProductPlan.planRequest.buildRequest.buildCommand {
            return true
        } else {
            return false
        }
    }

    public var generatePreprocessCommands: Bool {
        if case .generatePreprocessedFile = globalProductPlan.planRequest.buildRequest.buildCommand {
            return true
        } else {
            return false
        }
    }

    public var specRegistry: SpecRegistry {
        return platform?.specRegistryProvider.specRegistry ?? globalProductPlan.planRequest.workspaceContext.core.specRegistry
    }

    public var signingSettings: Settings.SigningSettings? {
        return settings.signingSettings
    }

    public var xcodeProductBuildVersion: ProductBuildVersion? {
        return workspaceContext.core.xcodeProductBuildVersion
    }

    public func expandedSearchPaths(for items: [String], scope: MacroEvaluationScope) -> [String] {
        return globalProductPlan.expandedSearchPaths(for: items, relativeTo: defaultWorkingDirectory, scope: scope)
    }

    public func targetSwiftDependencyScopes(for target: ConfiguredTarget, triple: LLVMTriple, variant: String) -> [MacroEvaluationScope] {
        let initialDeps = globalProductPlan.dependencies(of: target)
        var (allDeps, _) = transitiveClosure(initialDeps) {
            globalProductPlan.dependencies(of: $0)
        }
        // transitiveClosure algorithm invoked above is not reflexive.
        allDeps.append(contentsOf: initialDeps)
        return allDeps.compactMap { targetDependency in
            let dependencySettings = globalProductPlan.getTargetSettings(targetDependency)
            let dependencyScope = dependencySettings.globalScope

            // Only vend scopes of target dependencies which contain Swift code.
            // FIXME: What we would really like to know is if this target contains tasks which produce a .swiftmodule output. Seeing as there isn't currently a facility for doing that, we approximate by checking if the target contains any Swift sources.
            guard let standardTarget = targetDependency.target as? SWBCore.StandardTarget,
                  let sourcesBuildPhase = standardTarget.sourcesBuildPhase,
                  sourcesBuildPhase.containsSwiftSources(self.workspaceContext.workspace, self, dependencyScope, self.filePathResolver)
            else {
                return nil
            }

            if dependencyScope.evaluate(BuiltinMacros.DEPLOYMENT_LOCATION) && !dependencySettings.allowInstallAPIForTargetsSkippedInInstall(in: dependencyScope) {
                return nil
            }

            // We want to match this target's target triple (without the version) against a target triple in the dependency.
            // If we find one then we can bind a subscope with this triple and return it.
            // If we don't, then we want to find a triple among the dependency's triples which uses a compatible arch.
            // And if we still can't, then we return nil.
            var matchedTriple = triple
            let dependencyTriplesUnversioned = dependencySettings.triplesForStrings(dependencyScope.evaluate(BuiltinMacros.TARGET_TRIPLES)) {
                self.error("Internal error: \($0) for TARGET_TRIPLES in TaskProducer.targetSwiftDependencyScopes().")
            }.map({ $0.unversioned })
            if !dependencyTriplesUnversioned.contains(matchedTriple.unversioned) {
                guard let archSpec = try? workspaceContext.core.specRegistry.getSpec(matchedTriple.arch, ofType: ArchitectureSpec.self) else {
                    return nil
                }
                // Currently there is no more than one compatibility arch; first might not be correct otherwise
                // FIXME: There can be multiple compatibility archs today, but figuring out which ones we can use is out of scope for now. (Compatibility archs were never intended to be used the way we use them today.)
                let compatibilityTriples = archSpec.compatibilityArchs.map { compatibleArch in
                    var compatibleTriple = matchedTriple
                    compatibleTriple.arch = compatibleArch
                    return compatibleTriple
                }
                guard let compatibleTriple = compatibilityTriples.first(where: { compatibleTriple in
                    dependencyTriplesUnversioned.contains(compatibleTriple.unversioned)
                }) else {
                    return nil
                }
                matchedTriple = compatibleTriple
            }

            return dependencyScope
                .subscope(binding: BuiltinMacros.variantCondition, to: variant)
                .subscope(bindingTriple: matchedTriple)
        }
    }

    public var swiftMacroImplementationDescriptors: Set<SWBCore.SwiftMacroImplementationDescriptor>? {
        configuredTarget.flatMap { globalProductPlan.swiftMacroImplementationDescriptorsByTarget[$0] }
    }

    /// Returns true if eager linking is supported in this context and scope. The eager linking optimization is only permitted if certain criteria are met.
    public func supportsEagerLinking(scope: MacroEvaluationScope) -> Bool {
        let buildComponents = scope.evaluate(BuiltinMacros.BUILD_COMPONENTS)
        // Currently, eager linking (using TBDs to unblock linking early within a build invocation) and building with installapi (using TBDs to unblock linking between build invocations) are mutually exclusive.
        return buildComponents.contains("build") &&
            !scope.evaluate(BuiltinMacros.SUPPORTS_TEXT_BASED_API) &&
            scope.evaluate(BuiltinMacros.SWIFT_USE_INTEGRATED_DRIVER) && // Prerequisite for eager linking
            !SwiftCompilerSpec.shouldUseWholeModuleOptimization(for: scope).result && // off for WMO
            scope.evaluate(BuiltinMacros.EAGER_LINKING) && // Optimization is currently opt-in via this build setting
            settings.productType?.supportsEagerLinking == true && // The optimization is only valid for supported product types
            compileSourcesExportOnlySwiftSymbols(scope: scope) && // All exported symbols from compile sources must be from Swift sources
            !linkedLibrariesMayIntroduceExportedSymbols(scope: scope) // We must not be linking anything that introduces exported symbols
    }

    public func projectHeaderInfo(for target: Target) async throws -> ProjectHeaderInfo? {
        return try await workspaceContext.headerIndex.projectHeaderInfo[workspaceContext.workspace.project(for: target)]
    }

    public var projectLocation: Diagnostic.Location {
        return Workspace.projectLocation(for: self.configuredTarget?.target, workspace: self.workspaceContext.workspace)
    }

    public var canConstructAppIntentsMetadataTask: Bool {
        let scope = settings.globalScope
        let buildComponents = scope.evaluate(BuiltinMacros.BUILD_COMPONENTS)
        let isBuild = buildComponents.contains("build")
        // We want to enable metadata generation during localization export so the Intent strings are included in the exported XLIFF
        let isLocExport = buildComponents.contains("exportLoc")
        let indexEnableBuildArena = scope.evaluate(BuiltinMacros.INDEX_ENABLE_BUILD_ARENA)
        let isBundleProductType = productType?.conformsTo(identifier: "com.apple.product-type.bundle") ?? false
        let isStaticLibrary = scope.evaluate(BuiltinMacros.MACH_O_TYPE) == "staticlib"
        let isObject = scope.evaluate(BuiltinMacros.MACH_O_TYPE) == "mh_object"
        let result = (isBuild || isLocExport)
            && !indexEnableBuildArena
            && (isBundleProductType || isStaticLibrary || isObject)
            && isApplePlatform

        return result
    }

    public var canConstructAppIntentsSSUTask: Bool {
        let scope = settings.globalScope
        let buildComponents = scope.evaluate(BuiltinMacros.BUILD_COMPONENTS)
        let isBuild = buildComponents.contains("build")
        // We want to enable metadata generation during localization export so the Intent strings are included in the exported XLIFF
        let isLocInstall = buildComponents.contains("installLoc")
        let indexEnableBuildArena = scope.evaluate(BuiltinMacros.INDEX_ENABLE_BUILD_ARENA)
        let machOType = scope.evaluate(BuiltinMacros.MACH_O_TYPE)
        let isBundleProductType = productType?.conformsTo(identifier: "com.apple.product-type.bundle") ?? false
        return ((isBuild || isLocInstall) &&
                !indexEnableBuildArena &&
                machOType != "staticlib" &&
                isBundleProductType)
    }

    public var targetRequiredToBuildForIndexing: Bool {
        guard let configuredTarget else { return false }
        return globalProductPlan.targetsRequiredToBuildForIndexing.contains(configuredTarget)
    }

    public var targetShouldBuildModuleForInstallAPI: Bool {
        guard let configuredTarget else { return false }
        return globalProductPlan.targetsWhichShouldBuildModulesDuringInstallAPI?.contains(configuredTarget) ?? false
    }

    public var systemInfo: SystemInfo? {
        return workspaceContext.systemInfo
    }

    public func lookupLibclang(path: SWBUtil.Path) -> (libclang: SWBCore.Libclang?, version: Version?) {
        workspaceContext.core.lookupLibclang(path: path)
    }

    public func matchesAnyProjectIdentities(scope: SWBMacro.MacroEvaluationScope, projectIdentities: Set<String>) -> Bool {
        workspaceContext.core.pluginManager.extensions(of: SettingsBuilderExtensionPoint.self).contains(where: { ext in ext.matchesAnyProjectIdentities(scope: scope, projectIdentities: projectIdentities) })
    }
}

extension TaskProducerContext {
    private func compileSourcesExportOnlySwiftSymbols(scope: MacroEvaluationScope) -> Bool {
        guard let buildPhaseTarget = configuredTarget?.target as? BuildPhaseTarget,
              let sourcesBuildPhase = buildPhaseTarget.sourcesBuildPhase else { return false }

        // Ensure that the sources build phase only includes swift source files or source files which won't contribute exported symbols.
        // FIXME: Various types of sources which generate code that doesn't export any symbols could probably be added here.
        guard let swiftFileType = lookupFileType(identifier: "sourcecode.swift") else { return false }
        guard let applescriptFileType = lookupFileType(identifier: "sourcecode.applescript") else { return false }
        guard let doccFileType = lookupFileType(identifier: "folder.documentationcatalog") else { return false }
        let triples = triplesForStrings(scope.evaluate(BuiltinMacros.TARGET_TRIPLES)) {
            self.error("Internal error: \($0) for TARGET_TRIPLES in TaskProducerContext.compileSourcesExportOnlySwiftSymbols().")
        }
        for tripleSpecificSubscope in triples.map({ triple in
            scope.subscope(bindingTriple: triple)
        }) {
            let context = BuildFilesProcessingContext(tripleSpecificSubscope)
            guard !sourcesBuildPhase.buildFiles.contains(where: { buildFile in
                guard let resolvedBuildFileInfo = try? resolveBuildFileReference(buildFile),
                      !context.isExcluded(resolvedBuildFileInfo.absolutePath, platformFilters: buildFile.platformFilters, buildConfigurationFilters: buildFile.buildConfigurationFilters) else { return false }

                var fileIsOfOtherType = true
                for type in [swiftFileType, applescriptFileType, doccFileType] {
                    if resolvedBuildFileInfo.fileType.conformsTo(type) == true {
                        fileIsOfOtherType = false
                        break
                    }
                }
                return fileIsOfOtherType
            }) else { return false }

            // Check that we're not generating any C sources with exported symbols based on build settings.
            guard !tripleSpecificSubscope.generatesKernelExtensionModuleInfoFile(context, settings, sourcesBuildPhase) else { return false }
            guard !tripleSpecificSubscope.generatesAppleGenericVersioningFile(context) ||
                    tripleSpecificSubscope.evaluate(BuiltinMacros.VERSION_INFO_EXPORT_DECL).split(separator: " ").contains("static") ||
                    ["", "apple-generic-hidden"].contains(scope.evaluate(BuiltinMacros.VERSIONING_SYSTEM)) else {
                return false
            }
        }

        return true
    }

    private func linkedLibrariesMayIntroduceExportedSymbols(scope: MacroEvaluationScope) -> Bool {
        let dylibFileType = lookupFileType(identifier: "compiled.mach-o.dylib")
        let frameworkFileType = lookupFileType(identifier: "wrapper.framework")
        return computeFlattenedFrameworksPhaseBuildFiles(BuildFilesProcessingContext(scope), scope: scope).contains() { item in
            guard let resolvedBuildFileInfo = try? resolveBuildFileReference(item.file) else { return true }
            // FIXME: Depending on the contents, xcframeworks could be included here too.
            guard resolvedBuildFileInfo.fileType.conformsToAny([dylibFileType, frameworkFileType].compactMap({ $0 })) else { return true }
            return false
        }
    }

    // Object library directories hold only their own objects. Expand dependencies
    // in link order, even when a forwarding target has no objects for its variant.
    func linkInputs(_ filters: BuildFilesProcessingContext, scope: MacroEvaluationScope) -> [(file: BuildFile, owner: FrameworksPhaseResolver?, library: ObjectLibraryProduct?)] {
        var pending = computeFlattenedFrameworksPhaseBuildFiles(filters, scope: scope)
        pending.reverse()
        var visited = Set<Path>()
        var result: [(BuildFile, FrameworksPhaseResolver?, ObjectLibraryProduct?)] = []
        while let (file, owner, objectPath) = pending.popLast() {
            guard let path = objectPath else {
                result.append((file, owner, nil))
                continue
            }
            let resolver: any BuildFileResolution = owner ?? self
            let reference = try? resolver.resolveBuildFileReference(file).reference
            do {
                guard let library = try objectLibrary(for: file, reference: reference, path: path, owner: owner, scope: scope) else {
                    result.append((file, owner, nil))
                    continue
                }
                guard visited.insert(library.path).inserted else { continue }
                let libraryFilters = BuildFilesProcessingContext(library.scope)
                let dependencies = computeFlattenedFrameworksPhaseBuildFiles(libraryFilters, scope: library.scope, in: library.resolver)
                if scope.evaluate(BuiltinMacros.MACH_O_TYPE) != "objectlib" {
                    pending.append(contentsOf: dependencies.reversed().filter { $0.objectPath != nil })
                }
                if library.hasObjectInputs(libraryFilters, dependencies: dependencies) {
                    result.append((file, owner, library))
                }
            } catch {
                self.error("Unable to resolve build file: \(file) (\(error))")
            }
        }
        return result
    }

    func hasPrebuiltObjectLibrary(at directory: Path) -> Bool {
        let response = directory.join("args.resp")
        access(path: response)
        return fs.exists(response)
    }

    private func objectLibrary(for file: BuildFile, reference: Reference?, path: Path, owner: FrameworksPhaseResolver?, scope: MacroEvaluationScope) throws -> ObjectLibraryProduct? {
        let resolver: any BuildFileResolution = owner ?? self
        let target: ConfiguredTarget
        let settings: Settings
        let explicitVariant: String?
        if let product = (reference as? ProductReference)?.target as? StandardTarget {
            settings = resolver.settingsForProductReferenceTarget(product, parameters: resolver.settings.parameters)
            target = resolver.configuredTarget.flatMap {
                globalProductPlan.dependencies(of: $0).filter { $0.target === product }.only
            } ?? ConfiguredTarget(parameters: settings.parameters, target: product)
            explicitVariant = nil
        } else if let match = objectLibraryProducer(for: file, path: path, owner: owner) {
            target = match.target
            settings = match.settings
            explicitVariant = match.variant == "normal" ? nil : match.variant
        } else {
            return nil
        }

        let producer = settings.globalScope
        let requested = scope.evaluate(BuiltinMacros.CURRENT_VARIANT)
        let variantAware = scope.evaluate(BuiltinMacros.ENABLE_VARIANT_AWARE_STATIC_LINKING)
        let variant = explicitVariant ?? (variantAware && producer.evaluate(BuiltinMacros.BUILD_VARIANTS).contains(requested) ? requested : "normal")
        let variantScope = producer.subscope(binding: BuiltinMacros.variantCondition, to: variant)
        let slice = try variantScope.objectLibrarySlice(for: scope)
        let library = FrameworksPhaseResolver(context: self, settings: settings, scope: slice, producer: target)
        var aliases = settings.objectLibraryPaths(for: variant)
        let outputs = globalProductPlan.plannedProductOutputs[target]
        let standard = target.target as? StandardTarget
        func hasMatchingRule() -> Bool {
            guard let standard, !standard.buildRules.isEmpty, let sources = standard.sourcesBuildPhase else { return false }
            let filters = BuildFilesProcessingContext(slice)
            let conditions = standard.buildRules.compactMap { try? Self.projectBuildRule($0, settings: settings, core: workspaceContext.core).0 }
            return sources.buildFiles.contains { file in
                guard let input = try? library.resolveBuildFileReference(file),
                      !filters.isExcluded(input.absolutePath, platformFilters: file.platformFilters, buildConfigurationFilters: file.buildConfigurationFilters) else { return false }
                let candidate = FileToBuild(absolutePath: input.absolutePath, fileType: input.fileType, buildFile: file)
                return conditions.contains { $0.match(candidate, slice) != .none }
            }
        }
        let supplied = outputs == nil && library.configuredTarget == nil && (
            !target.target.customTasks.isEmpty ||
            standard?.buildPhases.contains(where: { $0 is ShellScriptBuildPhase || $0 is CopyFilesBuildPhase }) == true ||
            hasMatchingRule()
        )
        // A scoped build can reuse a multi-architecture product even when the
        // current request selects only one architecture. Scripts may supply a flat library.
        let slices = slice.objectLibrarySliceNames(for: scope).flatMap { name in aliases.map { $0.join(name) } }
        let directory = (slices + aliases).first { path in
            if let outputs {
                if outputs.contains(path.join("args.resp")) { return true }
                guard outputs.contains(path) else { return false }
                return !producer.evaluate(BuiltinMacros.SLICES).contains { outputs.contains(path.join($0)) }
            }
            return library.configuredTarget == nil && hasPrebuiltObjectLibrary(at: path)
        }
        let root = directory ?? (variantScope.evaluate(BuiltinMacros.TARGET_TRIPLES_BASE).count > 1 ? aliases[0].join(slice.evaluate(BuiltinMacros.CURRENT_SLICE_UNVERSIONED)) : aliases[0])
        let output: Path
        if outputs != nil, let source = globalProductPlan.objectLibraryCopySources[root],
           let name = try copiedObjectLibrarySlice(from: source, target: target, scope: scope) {
            output = root.join(name)
        } else {
            output = root
        }
        let response = output.join("args.resp")
        var inputs = [root]
        if outputs?.contains(response) ?? (directory != nil) {
            // Scripts may declare the individual files rather than the directory.
            // Object changes must trigger a relink even if the response file is unchanged.
            if let outputs {
                inputs = outputs.filter { $0 == output || output.isAncestor(of: $0) }.sorted()
            } else {
                inputs.append(response)
            }
        }
        if variant != "normal" && explicitVariant == nil {
            aliases += settings.objectLibraryPaths(for: "normal")
        }
        return ObjectLibraryProduct(resolver: library, scope: slice, path: output, inputs: inputs, supplied: directory != nil && (outputs != nil || supplied), aliases: aliases, usesFallback: variantAware && requested != "normal" && variant == "normal")
    }

    /// Copies declare the whole directory. Resolve their contents only after
    /// assembly has been planned, since the last build may have used different slices.
    private func copiedObjectLibrarySlice(from source: Path, target: ConfiguredTarget, scope: MacroEvaluationScope) throws -> String? {
        var source = source
        var target = target
        var visited = Set<Path>()
        copies: while visited.insert(source).inserted {
            for dependency in globalProductPlan.dependencies(of: target) {
                let settings = globalProductPlan.getTargetSettings(dependency)
                guard let variant = settings.objectLibraryVariant(at: source), let outputs = globalProductPlan.plannedProductOutputs[dependency] else { continue }
                let paths = settings.objectLibraryPaths(for: variant)
                if let next = paths.filter(outputs.contains).compactMap({ globalProductPlan.objectLibraryCopySources[$0] }).first {
                    source = next
                    target = dependency
                    continue copies
                }
                let producer = settings.globalScope.subscope(binding: BuiltinMacros.variantCondition, to: variant)
                let slice = try producer.objectLibrarySlice(for: scope)
                return slice.objectLibrarySliceNames(for: scope).first { name in
                    paths.contains { outputs.contains($0.join(name)) || outputs.contains($0.join(name).join("args.resp")) }
                }
            }
            return scope.objectLibrarySliceNames(for: scope).first { hasPrebuiltObjectLibrary(at: source.join($0)) }
        }
        return nil
    }

    private func objectLibraryProducer(for file: BuildFile, path: Path, owner: FrameworksPhaseResolver?) -> (target: ConfiguredTarget, settings: Settings, variant: String)? {
        let path = path.normalize()
        func match(_ target: ConfiguredTarget, _ settings: Settings) -> (ConfiguredTarget, Settings, String)? {
            guard let variant = settings.objectLibraryVariant(at: path) else { return nil }
            return (target, settings, variant)
        }

        let client = owner?.producer ?? configuredTarget
        let candidate = globalProductPlan.productPathsToProducingTargets[path] ?? client.flatMap {
            globalProductPlan.planRequest.buildGraph.producingTarget(for: file.buildableItem, in: $0)?.target
        }
        if let candidate, let producer = match(candidate, globalProductPlan.getTargetSettings(candidate)) {
            return producer
        }

        // The graph omits pruned targets and cannot infer a named reference's producer.
        // Only consider declared dependencies whose output matches the complete path.
        guard globalProductPlan.planRequest.buildRequest.dependencyScope == .buildRequest, let client else { return nil }
        let resolver: any BuildFileResolution = owner ?? self
        let filters = BuildFilesProcessingContext(resolver.settings.globalScope)
        for dependency in client.target.dependencies where filters.currentPlatformFilter.matches(dependency.platformFilters) && filters.currentBuildConfigurationFilter.matches(dependency.buildConfigurationFilters) {
            guard let target = workspaceContext.workspace.dynamicTarget(for: dependency.guid, dynamicallyBuildingTargets: dynamicallyBuildingTargets) as? StandardTarget else { continue }
            let settings = resolver.settingsForProductReferenceTarget(target, parameters: client.parameters)
            if let producer = match(ConfiguredTarget(parameters: settings.parameters, target: target), settings) {
                return producer
            }
        }
        return nil
    }

    func packageResolver(for target: Target, from parent: FrameworksPhaseResolver?, scope: MacroEvaluationScope) -> FrameworksPhaseResolver {
        let client: any BuildFileResolution = parent ?? self
        let settings = client.settingsForProductReferenceTarget(target, parameters: client.settings.parameters)
        var packageScope = settings.globalScope
        for condition in [BuiltinMacros.variantCondition, BuiltinMacros.archCondition, BuiltinMacros.normalizedUnversionedTripleCondition] {
            if let value = scope.values(for: condition)?.first {
                packageScope = packageScope.subscope(binding: condition, to: value)
            }
        }
        let producer = ConfiguredTarget(parameters: settings.parameters, target: target)
        return FrameworksPhaseResolver(context: self, settings: settings, scope: packageScope, producer: producer)
    }

    /// Visit package files in their declaring configuration for discovery and embedding.
    func forEachBuildFileIncludingPackages(in phase: BuildPhaseWithBuildFiles, _ visit: (BuildFile, Bool, () -> FilePathResolver) -> Void) {
        let scope = settings.globalScope
        var phases: [(BuildPhaseWithBuildFiles, Target?, FrameworksPhaseResolver?)] = [(phase, nil, nil)]
        var enqueuedPhaseGUIDs: Set<String> = [phase.guid]
        while let (phase, owner, parent) = phases.first {
            phases.removeFirst()
            lazy var resolver = owner.map { packageResolver(for: $0, from: parent, scope: scope) }
            lazy var phaseScope = resolver?.scope ?? scope
            for file in phase.buildFiles {
                if !file.platformFilters.isEmpty || !file.buildConfigurationFilters.isEmpty {
                    guard PlatformFilter(phaseScope).matches(file.platformFilters), BuildConfigurationFilter(phaseScope).matches(file.buildConfigurationFilters) else { continue }
                }
                visit(file, owner != nil || configuredTarget?.target.type == .packageProduct, { resolver?.filePathResolver ?? self.filePathResolver })
                guard case .targetProduct(let guid) = file.buildableItem, let target = workspaceContext.workspace.target(for: guid) else { continue }
                let frameworksPhase: FrameworksBuildPhase?
                if let product = target as? PackageProductTarget {
                    frameworksPhase = product.frameworksBuildPhase
                } else if let standard = target as? StandardTarget, workspaceContext.workspace.project(for: target).isPackage {
                    frameworksPhase = standard.frameworksBuildPhase
                } else {
                    continue
                }
                if let frameworksPhase, enqueuedPhaseGUIDs.insert(frameworksPhase.guid).inserted {
                    phases.append((frameworksPhase, target, resolver))
                }
            }
        }
    }

    /// Compute the flattened list of build files from the frameworks build phase after expanding package product targets.
    private func computeFlattenedFrameworksPhaseBuildFiles(_ buildFilesContext: BuildFilesProcessingContext, scope: MacroEvaluationScope, in owner: FrameworksPhaseResolver? = nil) -> [FrameworksPhaseInput] {
        let root: any BuildFileResolution = owner ?? self
        guard let rootTarget = root.settings.target as? BuildPhaseTarget, let frameworksPhase = rootTarget.frameworksBuildPhase else { return [] }

        // The ordered list of output files.
        var result: [FrameworksPhaseInput] = []

        // The set of phases we have visited.
        var visitedPhases = Set<Ref<FrameworksBuildPhase>>()

        // The lists of seen references, for deduplication.
        var seenReferenceGUIDs = Set<String>()

        // Process the worklist.
        func visit(_ phase: FrameworksBuildPhase, of phaseOwner: Target, from parent: FrameworksPhaseResolver?) {
            // If we have already visited this, we are done.
            guard visitedPhases.insert(Ref(phase)).inserted else { return }

            // Add entries for each item, if it is either unique or it is the top-level phase.
            let isTopLevel = phase === frameworksPhase
            lazy var packageOwner = packageResolver(for: phaseOwner, from: parent, scope: scope)
            lazy var packageFilters = BuildFilesProcessingContext(packageOwner.scope)
            for buildFile in phase.buildFiles {
                let conditional = !buildFile.platformFilters.isEmpty || !buildFile.buildConfigurationFilters.isEmpty
                let filters = !isTopLevel && conditional ? packageFilters : buildFilesContext
                // A package's configuration selects its dependencies. The consuming
                // target still controls file name exclusions for linking and embedding.
                if conditional, !filters.currentPlatformFilter.matches(buildFile.platformFilters) || !filters.currentBuildConfigurationFilter.matches(buildFile.buildConfigurationFilters) {
                    if let path = try? root.resolveBuildFileReference(buildFile).absolutePath,
                       case let .excluded(reason) = filters.filterState(of: path, platformFilters: buildFile.platformFilters, buildConfigurationFilters: buildFile.buildConfigurationFilters) {
                        emitFileExclusionDiagnostic(reason, filters, path, buildFile.platformFilters, buildFile.buildConfigurationFilters, .buildFile(buildFileGUID: buildFile.guid, buildPhaseGUID: phase.guid, targetGUID: phaseOwner.guid))
                    }
                    continue
                }

                if case .targetProduct(let guid) = buildFile.buildableItem,
                   case let target as PackageProductTarget = workspaceContext.workspace.target(for: guid),
                   let frameworksBuildPhase = target.frameworksBuildPhase {
                    if !globalProductPlan.dynamicallyBuildingTargets.contains(target) {
                        visit(frameworksBuildPhase, of: target, from: isTopLevel ? owner : packageOwner)
                        continue
                    }
                    // Dynamic variants are linked as frameworks and must pass
                    // the same filename exclusions as other linked products.
                }

                // File references from a package use its source root.
                let resolved: (reference: Reference, settings: Settings, absolutePath: Path, fileType: FileTypeSpec)? = try? root.resolveBuildFileReference(buildFile)
                let isObjectLibrary = resolved?.fileType.conformsTo(identifier: "compiled.object-library") == true || root.namedObjectLibraryPath(buildFile) != nil
                let usesPackageSettings = !isTopLevel && (isObjectLibrary || resolved?.fileType.identifier == "wrapper.xcframework")
                let fileOwner = usesPackageSettings ? packageOwner : owner
                let resolver: any BuildFileResolution = fileOwner ?? self
                let path = usesPackageSettings ? try? resolver.resolveBuildFileReference(buildFile).absolutePath : resolved?.absolutePath
                let inputPath = path ?? resolver.namedObjectLibraryPath(buildFile)
                let objectPath = isObjectLibrary ? inputPath : nil
                if let path = inputPath, case let .excluded(reason) = buildFilesContext.filterState(of: path, platformFilters: [], buildConfigurationFilters: []) {
                    emitFileExclusionDiagnostic(reason, buildFilesContext, path, buildFile.platformFilters, buildFile.buildConfigurationFilters, .buildFile(buildFileGUID: buildFile.guid, buildPhaseGUID: phase.guid, targetGUID: phaseOwner.guid))
                    continue
                }
                // If it doesn't have a path at all, then we include it, since something downstream may be using shenanigans to add an argument which doesn't need a full path but rather finds it via search paths.

                // If this is the top-level, we always add all entries, except references to package targets which produce nothing
                // (for example header-only modules): there is no file to link.
                if isTopLevel {
                    if !isObjectLibrary, case .targetProduct = buildFile.buildableItem,
                       isPackageTargetWithoutProduct(resolved?.settings, in: self) {
                        continue
                    }
                    result.append((buildFile, fileOwner, objectPath))
                    continue
                }

                // Otherwise, we must be traversing something reached via a package product, so we automatically deduplicate entries.
                switch buildFile.buildableItem {
                case .reference(let guid):
                    if seenReferenceGUIDs.insert(guid).inserted {
                        result.append((buildFile, fileOwner, objectPath))
                    }
                case .targetProduct(let guid):
                    if seenReferenceGUIDs.insert(guid).inserted,
                       isObjectLibrary || !isPackageTargetWithoutProduct(resolved?.settings, in: self) {
                        result.append((buildFile, fileOwner, objectPath))
                    }

                    // If this is *specifically* reference to a static library or an object file used as a product, we also look through that target's own link references.
                    //
                    // NOTE: This is a little gross, it might be nicer to simply make this a property of a package specific library target (or even the default behavior for static libraries and object files!)
                    if case let target as StandardTarget = workspaceContext.workspace.target(for: guid) {
                        if target.productTypeIdentifier == "com.apple.product-type.library.static" || target.productTypeIdentifier == "com.apple.product-type.objfile", let phase = target.frameworksBuildPhase {
                            visit(phase, of: target, from: packageOwner)
                        }
                    }
                case .namedReference:
                    result.append((buildFile, fileOwner, objectPath))
                }
            }
        }
        visit(frameworksPhase, of: rootTarget, from: owner)

        return result
    }
}

private typealias FrameworksPhaseInput = (file: BuildFile, owner: FrameworksPhaseResolver?, objectPath: Path?)

extension ArtifactBundleMetadata.VariantMetadata {
    func matches(_ scope: MacroEvaluationScope) -> Bool {
        guard let supportedTriples else { return true }
        let triple = scope.evaluate(BuiltinMacros.CURRENT_TARGET_TRIPLE)
        return supportedTriples.contains { compareUnversionedTripleStrings($0, triple) }
    }
}

extension MacroEvaluationScope {
    func objectLibrarySlice(for consumer: MacroEvaluationScope) throws -> MacroEvaluationScope {
        if evaluate(BuiltinMacros.USE_TRIPLE_INDEXED_SLICES) {
            return try subscope(bindingTriple: LLVMTriple(consumer.evaluate(BuiltinMacros.CURRENT_TARGET_TRIPLE)))
        }
        let arch = consumer.evaluate(BuiltinMacros.CURRENT_ARCH)
        let requested = try subscope(bindingTripleForArch: arch)
        guard let base = requested.evaluate(BuiltinMacros.COHORT_BASE_ARCH).nilIfEmpty, base != arch else { return requested }
        return try subscope(bindingTripleForArch: base)
    }

    /// A staged library can contain more platforms than its copy target supports.
    /// Prefer the exact consumer slice before a shared cohort slice.
    func objectLibrarySliceNames(for consumer: MacroEvaluationScope) -> [String] {
        let triple = consumer.evaluate(BuiltinMacros.CURRENT_TARGET_TRIPLE_UNVERSIONED)
        let arch = consumer.evaluate(BuiltinMacros.CURRENT_ARCH)
        let configured = evaluate(BuiltinMacros.CURRENT_SLICE_UNVERSIONED)
        let base = evaluate(BuiltinMacros.COHORT_BASE_ARCH)
        return [triple, arch, configured, base].filter { !$0.isEmpty }.removingDuplicates()
    }

    var testAnchorPath: Path {
        evaluate(BuiltinMacros.DERIVED_SOURCES_DIR).join("test_anchor.swift")
    }

    func generatesTestSources(_ filters: BuildFilesProcessingContext, globalScope: MacroEvaluationScope) -> Bool {
        (globalScope.evaluate(BuiltinMacros.GENERATE_TEST_ANCHOR) && !filters.isExcluded(globalScope.testAnchorPath, platformFilters: [], buildConfigurationFilters: []))
            || (evaluate(BuiltinMacros.GENERATE_TEST_ENTRY_POINT) && !filters.isExcluded(evaluate(BuiltinMacros.GENERATED_TEST_ENTRY_POINT_PATH), platformFilters: [], buildConfigurationFilters: []))
    }
}

struct ObjectLibraryProduct {
    let resolver: FrameworksPhaseResolver
    let scope: MacroEvaluationScope
    let path: Path
    let inputs: [Path]
    let supplied: Bool
    let aliases: [Path]
    let usesFallback: Bool

    fileprivate func hasObjectInputs(_ filters: BuildFilesProcessingContext, dependencies: [FrameworksPhaseInput]) -> Bool {
        if supplied { return true }
        guard resolver.context.globalProductPlan.plannedProductOutputs[resolver.producer] == nil,
              let target = resolver.producer.target as? StandardTarget, let sources = target.sourcesBuildPhase else { return false }
        return scope.evaluate(BuiltinMacros.GENERATE_PRELINK_OBJECT_FILE)
            || resolver.hasObjectProducingSources(sources, scope: scope, filters: filters)
            || dependencies.contains { resolver.linkedFileType($0.file)?.conformsTo(identifier: "compiled.mach-o.objfile") == true }
    }
}

struct FrameworksPhaseResolver: BuildFileResolution {
    let context: TaskProducerContext
    let settings: Settings
    let filePathResolver: FilePathResolver
    let producer: ConfiguredTarget
    let scope: MacroEvaluationScope

    init(context: TaskProducerContext, settings: Settings, scope: MacroEvaluationScope, producer: ConfiguredTarget) {
        self.context = context
        self.settings = settings
        self.scope = scope
        self.filePathResolver = FilePathResolver(scope: scope)
        self.producer = producer
    }

    // A scoped request can read an existing library without scheduling its producer.
    var configuredTarget: ConfiguredTarget? {
        let plan = context.globalProductPlan
        return plan.planRequest.buildGraph.allTargets.contains(plan.originalConfiguredTarget(for: producer)) ? producer : nil
    }

    var workspaceContext: WorkspaceContext { context.workspaceContext }
    var platform: SWBCore.Platform? { settings.platform }
    var globalTargetInfoProvider: any GlobalTargetInfoProvider { context.globalProductPlan }
}

extension BuildFileResolution {
    fileprivate func linkedFileType(_ file: BuildFile) -> FileTypeSpec? {
        if case .namedReference(_, let identifier) = file.buildableItem {
            return lookupFileType(identifier: identifier)
        }
        return try? resolveBuildFileReference(file).fileType
    }

    fileprivate func hasObjectProducingSources(_ sources: SourcesBuildPhase, scope: MacroEvaluationScope, filters: BuildFilesProcessingContext, rules: (any BuildRuleSet)? = nil) -> Bool {
        sources.buildFiles.contains { file in
            guard let input = try? resolveBuildFileReference(file) else { return false }
            guard input.fileType.identifier != "sourcecode.applescript",
                  !filters.isExcluded(input.absolutePath, platformFilters: file.platformFilters, buildConfigurationFilters: file.buildConfigurationFilters) else { return false }
            guard input.fileType.conformsToAny(workspaceContext.core.specRegistry.headerFileTypes) else { return true }
            // installAPI runs rules that can generate sources without linking a binary.
            guard let rules, scope.evaluate(BuiltinMacros.BUILD_COMPONENTS).contains("api") else { return false }
            let candidate = FileToBuild(absolutePath: input.absolutePath, fileType: input.fileType, buildFile: file)
            return rules.match(candidate, scope).action?.supportsInstallAPI == true
        } || scope.generatesTestSources(filters, globalScope: settings.globalScope) || scope.generatesAppleGenericVersioningFile(filters) || scope.generatesKernelExtensionModuleInfoFile(filters, settings, sources)
    }

    func namedObjectLibraryPath(_ file: BuildFile) -> Path? {
        guard case .namedReference(let name, let identifier) = file.buildableItem,
              lookupFileType(identifier: identifier)?.conformsTo(identifier: "compiled.object-library") == true else { return nil }
        let directory = settings.project?.sourceRoot ?? workspaceContext.workspace.path.dirname
        return directory.join(name).normalize()
    }
}

/// Returns true if `target` is a Swift package target which will not produce anything to link, for example a header-only module.
///
/// Such a target has no sources to compile and nothing linked into it, so its link task is never created and no task
/// outputs its product. Listing that product as a linker input would make the link wait for a file which can never exist.
/// Any build phase which could produce output other than through build files (scripts, copy files, ...) makes this return false.
private func isPackageTargetWithoutProduct(_ settings: Settings?, in context: TaskProducerContext) -> Bool {
    guard let settings, let target = settings.target as? StandardTarget, context.workspaceContext.workspace.project(for: target).isPackage else {
        return false
    }
    let scope = settings.globalScope
    if !target.buildRules.isEmpty, !scope.evaluate(BuiltinMacros.PRODUCT_TYPE_HAS_STUB_BINARY),
       let outputs = context.globalProductPlan.plannedProductOutputs[ConfiguredTarget(parameters: settings.parameters, target: target)] {
        let directory = scope.evaluate(BuiltinMacros.TARGET_BUILD_DIR)
        return !scope.evaluate(BuiltinMacros.BUILD_VARIANTS).contains { variant in
            let variantScope = scope.subscope(binding: BuiltinMacros.variantCondition, to: variant)
            return outputs.contains(directory.join(variantScope.evaluate(BuiltinMacros.EXECUTABLE_PATH)))
        }
    }
    lazy var platform = PlatformFilter(settings.globalScope)
    lazy var configuration = BuildConfigurationFilter(settings.globalScope)
    return target.buildPhases.allSatisfy { phase in
        switch phase {
        case is HeadersBuildPhase:
            // Headers are neither compiled nor linked.
            return true
        case let phase as BuildPhaseWithBuildFiles:
            // Build files which are filtered out for the current platform or configuration are neither compiled nor linked.
            return !phase.buildFiles.contains { buildFile in
                (buildFile.platformFilters.isEmpty || platform.matches(buildFile.platformFilters))
                    && (buildFile.buildConfigurationFilters.isEmpty || configuration.matches(buildFile.buildConfigurationFilters))
            }
        default:
            return false
        }
    }
}

/// This class adapts the TaskGenerationDelegate protocol used by the Core to that provided by the producer delegate API.
class ProducerBasedTaskGenerationDelegate: TaskGenerationDelegate {
    let producer: StandardTaskProducer
    let context: TaskProducerContext
    let taskOptions: TaskOrderingOptions
    let staleFileRemovalScope: StaleFileRemovalScope
    var tasks: [any PlannedTask] = []
    var outputs: [FileToBuild] = []

    init(producer: StandardTaskProducer, context: TaskProducerContext, taskOptions: TaskOrderingOptions = [], staleFileRemovalScope: StaleFileRemovalScope = .target) {
        self.producer = producer
        self.context = context
        self.taskOptions = taskOptions
        self.staleFileRemovalScope = staleFileRemovalScope
    }

    func diagnosticsEngine(for target: ConfiguredTarget?) -> DiagnosticProducingDelegateProtocolPrivate<DiagnosticsEngine> {
        return context.delegate.diagnosticsEngine(for: target)
    }

    var diagnosticContext: DiagnosticContextData {
        return DiagnosticContextData(target: context.configuredTarget)
    }

    func beginActivity(ruleInfo: String, executionDescription: String, signature: ByteString, target: ConfiguredTarget?, parentActivity: ActivityID?) -> ActivityID {
        context.delegate.beginActivity(ruleInfo: ruleInfo, executionDescription: executionDescription, signature: signature, target: target, parentActivity: parentActivity)
    }

    func endActivity(id: ActivityID, signature: ByteString, status: BuildOperationTaskEnded.Status) {
        context.delegate.endActivity(id: id, signature: signature, status: status)
    }

    func emit(data: [UInt8], for activity: ActivityID, signature: ByteString) {
        context.delegate.emit(data: data, for: activity, signature: signature)
    }

    func emit(diagnostic: Diagnostic, for activity: ActivityID, signature: ByteString) {
        context.delegate.emit(diagnostic: diagnostic, for: activity, signature: signature)
    }

    var hadErrors: Bool {
        context.delegate.hadErrors
    }

    func createVirtualNode(_ name: String) -> PlannedVirtualNode {
        return context.createVirtualNode(name)
    }

    func createNode(_ path: Path) -> PlannedPathNode {
        return context.createNode(path)
    }

    func createDirectoryTreeNode(_ path: Path, excluding: [String]) -> PlannedDirectoryTreeNode {
        return context.createDirectoryTreeNode(path, excluding: excluding)
    }

    func createBuildDirectoryNode(absolutePath path: Path) -> PlannedPathNode {
        return context.createBuildDirectoryNode(absolutePath: path)
    }

    func declareOutput(_ file: FileToBuild) {
        outputs.append(file)
    }

    func declareGeneratedTBDFile(_ path: Path, forVariant variant: String) {
        context.addGeneratedTBDFile(path, forVariant: variant)
    }

    func declareGeneratedSwiftObjectiveCHeaderFile(_ path: Path, architecture: String) {
        context.addGeneratedSwiftObjectiveCHeaderFile(path, architecture: architecture)
    }

    func declareGeneratedSwiftConstMetadataFile(_ path: Path, architecture: String) {
        context.addGeneratedSwiftConstMetadataFile(path, architecture: architecture)
    }

    func declareGeneratedSourceFile(_ path: Path) {
        context.addGeneratedSourceFile(path)
    }

    func declareGeneratedInfoPlistContent(_ path: Path) {
        context.addGeneratedInfoPlistContent(path)
    }

    func declareGeneratedPrivacyPlistContent(_ path: Path) {
        context.addPrivacyContentPlistContent(path)
    }

    var additionalCodeSignInputs: OrderedSet<Path> {
        return context.additionalCodeSignInputs
    }

    var buildDirectories: Set<Path> {
        assert(context.phase == .taskGeneration)
        return context.globalProductPlan.buildDirectories.paths
    }

    func createTask(_ builder: inout PlannedTaskBuilder) {
        // Associate the target.
        builder.forTarget = context.configuredTarget
        builder.staleFileRemovalScope = staleFileRemovalScope

        let orderingOptions = self.taskOptions.union(builder.additionalTaskOrderingOptions)
        // A compilation or linking requirement should have a priority of at least `unblocksDownstreamTasks`
        if !orderingOptions.isDisjoint(with: [.compilationRequirement, .linkingRequirement]) {
            builder.priority = max(.unblocksDownstreamTasks, builder.priority)
        }

        if builder.enableSandboxing {
            context.sandbox(builder: &builder, delegate: self)
        }

        let task = context.createTask(orderingOptions, &builder)

        if orderingOptions.contains(.outputForCASSandbox) {
            context.addCASSandboxOutputs(task)
        }
        if orderingOptions.contains(.objcOutputForCASSandbox) {
            context.addCASSandboxObjCOutputs(task)
        }

        tasks.append(task)
    }

    func createGateTask(inputs: [any PlannedNode], output: any PlannedNode, name: String?, mustPrecede: [any PlannedTask], taskConfiguration: (inout PlannedTaskBuilder) -> Void) {
        let gateTask = context.createGateTask(inputs, output: output, name: name, mustPrecede: mustPrecede) { builder in
            taskConfiguration(&builder)

            builder.forTarget = context.configuredTarget
        }

        tasks.append(gateTask)
    }

    var taskActionCreationDelegate: any TaskActionCreationDelegate { return context.delegate.taskActionCreationDelegate }

    var clientDelegate: any CoreClientDelegate { return context.delegate.clientDelegate }

    func createOrReuseSharedNodeWithIdentifier(_ ident: String, creator: () -> (any PlannedNode, any Sendable)) -> (any PlannedNode, any Sendable) {
        return context.globalProductPlan.sharedIntermediateNodes.getOrInsert(ident, creator)
    }

    func registerSharedPCHOrderingDependency(_ ident: String, orderingNode: any PlannedNode) {
        guard let configuredTarget = context.configuredTarget,
              let targetGateNodes = context.globalProductPlan.targetGateNodes[configuredTarget] else {
            return
        }
        let ordering = context.globalProductPlan.sharedPCHOrdering.getOrInsert(ident) {
            GlobalProductPlan.SharedPCHOrdering(orderingNode: orderingNode, inputs: SWBMutex([]))
        }
        ordering.inputs.withLock { $0.append(targetGateNodes.startCompilingNode) }
    }

    func access(path: Path) {
        producer.access(path: path)
    }

    func readFileContents(_ path: Path) throws -> ByteString {
        return try producer.readFileContents(path)
    }

    func fileExists(at path: Path) -> Bool {
        return producer.fileExists(at: path)
    }

    func recordAttachment(contents: SWBUtil.ByteString) -> SWBUtil.Path {
        return producer.recordAttachment(contents: contents)
    }

    var userPreferences: UserPreferences {
        return context.workspaceContext.userPreferences
    }
}


/// This class adapts the TaskGenerationDelegate protocol used by the Core to that provided by the producer delegate API, to provide phase ordering among tasks created by different `PhasedTaskProducers`.
///
/// This delegate auto-attaches constructed tasks to the phase ordering gates.
class PhasedProducerBasedTaskGenerationDelegate: ProducerBasedTaskGenerationDelegate {
    let phaseStartNodes: [any PlannedNode]
    let phaseEndTask: any PlannedTask

    init(producer: PhasedTaskProducer, context: TaskProducerContext, taskOptions: TaskOrderingOptions = [], staleFileRemovalScope: StaleFileRemovalScope = .target, phaseStartNodes: [any PlannedNode], phaseEndTask: any PlannedTask) {
        self.phaseStartNodes = phaseStartNodes
        self.phaseEndTask = phaseEndTask
        super.init(producer: producer, context: context, taskOptions: taskOptions, staleFileRemovalScope: staleFileRemovalScope)
    }

    override func createTask(_ builder: inout PlannedTaskBuilder) {
        // Attach the phase.
        let orderingOptions = self.taskOptions.union(builder.additionalTaskOrderingOptions)
        if !orderingOptions.contains(.ignorePhaseOrdering) {
            builder.inputs += phaseStartNodes
        }
        if !orderingOptions.contains(.excludedFromTargetEnd) {
            builder.mustPrecede.append(phaseEndTask)
        }

        super.createTask(&builder)
    }

    override func createGateTask(inputs: [any PlannedNode], output: any PlannedNode, name: String?, mustPrecede: [any PlannedTask], taskConfiguration: (inout PlannedTaskBuilder) -> Void) {
        super.createGateTask(inputs: inputs, output: output, name: name, mustPrecede: mustPrecede) { builder in
            taskConfiguration(&builder)

            // Attach the phase.
            builder.inputs += phaseStartNodes
            builder.mustPrecede.append(phaseEndTask)
        }
    }
}

fileprivate extension Result where Success: Spec & IdentifiedSpecType, Failure == any Error {
    init(_ workspaceContext: WorkspaceContext, _ settings: Settings) {
        self = Result { try workspaceContext.core.specRegistry.getSpec(domain: settings.platform?.name ?? "", ofType: Success.self) }
    }
}
