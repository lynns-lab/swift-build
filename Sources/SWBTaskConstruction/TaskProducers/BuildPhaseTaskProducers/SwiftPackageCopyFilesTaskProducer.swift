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

import class Foundation.Bundle
import class Foundation.FileHandle

import SWBCore
import SWBUtil
import SWBMacro

/// Produces tasks for a runtime-synthesized build phase includes linked frameworks produced by package targets, into non-package targets.
final class SwiftPackageCopyFilesTaskProducer: CopyFilesTaskProducer {
    static func buildFilesForPackages(context: TargetTaskProducerContext, frameworksBuildPhase: FrameworksBuildPhase?) -> [BuildFile] {
        let scope = context.settings.globalScope
        var processedBuildFileGUIDs = [String]()

        func lookupProductType(_ ident: String) -> ProductTypeSpec? {
            do {
                return try context.getSpec(ident, ofType: ProductTypeSpec.self)
            } catch {
                context.error("Couldn't look up product type '\(ident)' in domain '\(context.domain)': \(error)")
                return nil
            }
        }

        // Do not embed frameworks into frameworks, application extensions (except watch extensions) or static libraries.
        let productTypeIdentifier = scope.evaluate(BuiltinMacros.PRODUCT_TYPE)
        if !productTypeIdentifier.isEmpty, let productType = lookupProductType(productTypeIdentifier), productType.conformsTo(identifier: "com.apple.product-type.framework") || (productType.conformsTo(identifier: "com.apple.product-type.app-extension") && !productType.conformsTo(identifier: "com.apple.product-type.watchkit2-extension")) || !(productType.isWrapper) {
            return []
        }

        func recursiveBuildFilesForPackageProducts(phase: BuildPhaseWithBuildFiles) -> [BuildFile] {
            var buildFiles: [BuildFile] = []
            context.forEachBuildFileIncludingPackages(in: phase) { file, inPackage, resolver in
                // Direct framework references use the explicit copy phase.
                if inPackage {
                    if case .reference = file.buildableItem {
                        buildFiles.append(BuildFile(copying: file, filePathResolver: resolver()))
                    } else {
                        buildFiles.append(file)
                    }
                }
                if case .targetProduct(let guid) = file.buildableItem,
                   let target = context.workspaceContext.workspace.target(for: guid) as? PackageProductTarget,
                   context.globalProductPlan.dynamicallyBuildingTargets.contains(target), !processedBuildFileGUIDs.contains(file.guid) {
                    processedBuildFileGUIDs.append(file.guid)
                    buildFiles.append(BuildFile(guid: "\(target.guid)-\(file.guid)", targetProductGuid: target.guid))
                }
            }
            return buildFiles
        }

        func shouldEmbedXCFramework(path xcframeworkPath: Path) throws -> Bool {
            let xcFramework = try XCFramework(path: xcframeworkPath, fs: context.fs)
            guard let library = xcFramework.findLibrary(sdk: context.sdk, sdkVariant: context.sdkVariant, architectures: scope.evaluate(BuiltinMacros.ARCHS)) else { return false }

            switch library.libraryType {
            case .dynamicLibrary:
                return true

            case .staticLibrary:
                return false

            case .framework:
                let rootPathToFramework = xcframeworkPath.join(library.libraryIdentifier)
                let frameworkPath = rootPathToFramework.join(library.libraryPath)
                let machOInfo = try context.globalProductPlan.planRequest.buildRequestContext.getCachedMachOInfo(at: frameworkPath)

                switch machOInfo.linkage {
                case .macho(let fileType):
                    switch fileType {
                    case .dylib:
                        return !context.skipDynamicFrameworks
                    case .object:
                        return !context.skipStaticFrameworks
                    default:
                        return true
                    }
                case .static:
                    return !context.skipStaticFrameworks
                }

            case .unknown(_):
                return false // Embedding unknown files will likely only end up tripping up validation, so we should not do that.
            }
        }

        func frameworksFor(phase: BuildPhaseWithBuildFiles?, outputPathsToFilter: [Path]) -> [BuildFile] {
            guard let phase else { return [] }
            return recursiveBuildFilesForPackageProducts(phase: phase).filter { buildFile in
                guard let resolvedBuildFile = try? context.resolveBuildFileReference(buildFile) else { return false }
                // If the given framework is already embedded by the explicit Copy Frameworks phase, skip it, unless its dynamic variant is being used.
                guard buildFile.buildsDynamically(context) || !outputPathsToFilter.contains(resolvedBuildFile.absolutePath) else { return false }
                //  We do not need to do a conformance check here because we do not expect package products to ever have build files for any subtypes of these file types.
                if resolvedBuildFile.fileType.identifier == "wrapper.xcframework" {
                    do {
                        return try shouldEmbedXCFramework(path: resolvedBuildFile.absolutePath)
                    } catch {
                        context.error(error.localizedDescription)
                        // Fall back to embedding the XCFramework.
                        return true
                    }
                }
                return resolvedBuildFile.fileType.identifier == "wrapper.framework"
            }
        }

        if let frameworksBuildPhase {
            let outputPaths = frameworksBuildPhase.buildFiles.compactMap { try? context.resolveBuildFileReference($0).absolutePath }
            let buildFilesToInclude = frameworksFor(phase: frameworksBuildPhase, outputPathsToFilter: outputPaths)

            // Filters belong to the declaring package. Deduplicate the selected
            // files before the copy phase runs in the consuming app's configuration.
            var seen = Set<Path>()
            return buildFilesToInclude.compactMap { file in
                guard let path = try? context.resolveBuildFileReference(file).absolutePath, seen.insert(path).inserted else { return nil }
                if case .targetProduct(let guid) = file.buildableItem {
                    return BuildFile(guid: file.guid, targetProductGuid: guid)
                }
                return file
            }
        } else {
            return []
        }
    }

    private let generatedBuildPhase: CopyFilesBuildPhase

    init(_ context: TargetTaskProducerContext, phaseStartNodes: [any PlannedNode], phaseEndNode: any PlannedNode, phaseEndTask: any PlannedTask, frameworksBuildPhase: FrameworksBuildPhase?) {
        let configuredTarget = context.configuredTarget! // We assume a `TargetTaskProducerContext` always has an associated configured target.

        let guid = "\(configuredTarget.target.guid)-package-copy-files-phase"
        let buildFiles = Self.buildFilesForPackages(context: context, frameworksBuildPhase: frameworksBuildPhase)
        let destinationSubfolder = context.settings.globalScope.namespace.parseString("$(CONTENTS_FOLDER_PATH)/Frameworks")
        let destinationSubpath = context.settings.globalScope.namespace.parseString("")
        self.generatedBuildPhase = CopyFilesBuildPhase(guid: guid, buildFiles: buildFiles, destinationSubfolder: destinationSubfolder, destinationSubpath: destinationSubpath, runOnlyForDeploymentPostprocessing: false)

        super.init(context, buildPhase: generatedBuildPhase, phaseStartNodes: phaseStartNodes, phaseEndNode: phaseEndNode, phaseEndTask: phaseEndTask)
    }
}

fileprivate extension BuildFile {
    func buildsDynamically(_ context: TaskProducerContext) -> Bool {
        if case .targetProduct(let guid) = buildableItem, let target = context.workspaceContext.workspace.target(for: guid) {
            return context.globalProductPlan.dynamicallyBuildingTargets.contains(target)
        } else {
            return false
        }
    }
}

fileprivate extension TargetTaskProducerContext {
    var skipDynamicFrameworks: Bool {
        return settings.globalScope.evaluate(BuiltinMacros.PACKAGE_SKIP_AUTO_EMBEDDING_DYNAMIC_BINARY_FRAMEWORKS)
    }

    var skipStaticFrameworks: Bool {
        return settings.globalScope.evaluate(BuiltinMacros.PACKAGE_SKIP_AUTO_EMBEDDING_STATIC_BINARY_FRAMEWORKS)
    }
}
