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
import Foundation

@_spi(Testing) import SWBUtil
import SWBBuildSystem
import SWBCore
import SWBTaskExecution
import SWBTestSupport

@Suite(.disabled(if: getEnvironmentVariable("CI")?.isEmpty == false, "tests run too slowly in CI"), .requireXcode16())
fileprivate struct GenericTaskCachingTests: CoreBasedTests {
    @Test(.requireSDKs(.macOS), .requireHostOS(.macOS))
    func realityToolCachingBasics() async throws {
        try await withTemporaryDirectory { tmpDir in
            let testProject = TestProject(
                "aProject",
                sourceRoot: tmpDir,
                groupTree: TestGroup(
                    "SomeFiles",
                    children: [
                        TestFile("Reality.rkassets"),
                    ]),
                buildConfigurations: [
                    TestBuildConfiguration(
                        "Debug",
                        buildSettings: [
                            "SDKROOT": "macosx",
                            "CODE_SIGNING_ALLOWED": "NO",
                            "GENERATE_INFOPLIST_FILE": "YES",
                            "PRODUCT_NAME": "$(TARGET_NAME)",
                            "VERSIONING_SYSTEM": "apple-generic",
                            "DSTROOT": tmpDir.join("dstroot").str,
                            "ENABLE_GENERIC_TASK_CACHING": "YES",
                            "GENERIC_TASK_CACHE_ENABLE_DIAGNOSTIC_REMARKS": "YES",
                        ]),
                ],
                targets: [
                    TestStandardTarget(
                        "FrameworkTarget",
                        type: .framework,
                        buildPhases: [
                            TestResourcesBuildPhase([
                                TestBuildFile("Reality.rkassets"),
                            ]),
                        ]
                    ),
                ])

            let core = try await getCore()
            let tester = try await BuildOperationTester(core, testProject, simulated: false)
            let SRCROOT = tester.workspace.projects[0].sourceRoot
            try localFS.createDirectory(SRCROOT.join("Reality.rkassets"))

            try await tester.checkBuild(parameters: BuildParameters(configuration: "Debug", overrides: ["CCHROOT": tmpDir.join("cchroot").str]), runDestination: .macOS) { results in
                results.checkTask(.matchRuleType("RealityAssetsCompile")) { task in
                    task.checkCommandLineContainsUninterrupted(["compile", "--platform", "macosx", "--deployment-target", core.loadSDK(.macOS).defaultDeploymentTarget, "-o", "\(SRCROOT.str)/build/Debug/FrameworkTarget.framework/Versions/A/Resources/Reality.reality", "\(SRCROOT.str)/Reality.rkassets"])
                }
                results.checkNoTask(.matchRuleType("RealityAssetsSchemaGen"))
                results.checkRemark(.prefix("caching result"))
                results.checkNoErrors()
            }

            try await tester.checkBuild(runDestination: .macOS, buildCommand: BuildCommand.cleanBuildFolder(style: .regular), body: { _ in })

            try await tester.checkBuild(parameters: BuildParameters(configuration: "Debug", overrides: ["CCHROOT": tmpDir.join("cchroot").str]), runDestination: .macOS) { results in
                results.checkTask(.matchRuleType("RealityAssetsCompile")) { task in
                    task.checkCommandLineContainsUninterrupted(["compile", "--platform", "macosx", "--deployment-target", core.loadSDK(.macOS).defaultDeploymentTarget, "-o", "\(SRCROOT.str)/build/Debug/FrameworkTarget.framework/Versions/A/Resources/Reality.reality", "\(SRCROOT.str)/Reality.rkassets"])
                }
                results.checkNoTask(.matchRuleType("RealityAssetsSchemaGen"))
                results.checkRemark(.prefix("replaying cache hit"))
                results.checkNoErrors()
            }

            try await tester.checkBuild(runDestination: .macOS, buildCommand: BuildCommand.cleanBuildFolder(style: .regular), body: { _ in })

            try localFS.write(SRCROOT.join("Reality.rkassets/foo.txt"), contents: "Foo")

            try await tester.checkBuild(parameters: BuildParameters(configuration: "Debug", overrides: ["CCHROOT": tmpDir.join("cchroot").str]), runDestination: .macOS) { results in
                results.checkTask(.matchRuleType("RealityAssetsCompile")) { task in
                    task.checkCommandLineContainsUninterrupted(["compile", "--platform", "macosx", "--deployment-target", core.loadSDK(.macOS).defaultDeploymentTarget, "-o", "\(SRCROOT.str)/build/Debug/FrameworkTarget.framework/Versions/A/Resources/Reality.reality", "\(SRCROOT.str)/Reality.rkassets"])
                }
                results.checkNoTask(.matchRuleType("RealityAssetsSchemaGen"))
                results.checkRemark(.prefix("caching result"))
                results.checkNoErrors()
            }

            try await tester.checkBuild(runDestination: .macOS, buildCommand: BuildCommand.cleanBuildFolder(style: .regular), body: { _ in })

            try localFS.remove(SRCROOT.join("Reality.rkassets/foo.txt"))

            try await tester.checkBuild(parameters: BuildParameters(configuration: "Debug", overrides: ["CCHROOT": tmpDir.join("cchroot").str]), runDestination: .macOS) { results in
                results.checkTask(.matchRuleType("RealityAssetsCompile")) { task in
                    task.checkCommandLineContainsUninterrupted(["compile", "--platform", "macosx", "--deployment-target", core.loadSDK(.macOS).defaultDeploymentTarget, "-o", "\(SRCROOT.str)/build/Debug/FrameworkTarget.framework/Versions/A/Resources/Reality.reality", "\(SRCROOT.str)/Reality.rkassets"])
                }
                results.checkNoTask(.matchRuleType("RealityAssetsSchemaGen"))
                results.checkRemark(.prefix("replaying cache hit"))
                results.checkNoErrors()
            }
        }
    }

    @Test(.requireSDKs(.iOS), .requireHostOS(.macOS))
    func ibtoolCachingBasics() async throws {
        try await withTemporaryDirectory { tmpDir in
            let testProject = TestProject(
                "aProject",
                sourceRoot: tmpDir,
                groupTree: TestGroup(
                    "SomeFiles",
                    children: [
                        TestFile("Main.storyboard"),
                    ]),
                buildConfigurations: [
                    TestBuildConfiguration(
                        "Debug",
                        buildSettings: [
                            "SDKROOT": "iphoneos",
                            "CODE_SIGNING_ALLOWED": "NO",
                            "GENERATE_INFOPLIST_FILE": "YES",
                            "PRODUCT_NAME": "$(TARGET_NAME)",
                            "VERSIONING_SYSTEM": "apple-generic",
                            "DSTROOT": tmpDir.join("dstroot").str,
                            "ENABLE_GENERIC_TASK_CACHING": "YES",
                            "GENERIC_TASK_CACHE_ENABLE_DIAGNOSTIC_REMARKS": "YES",
                        ]),
                ],
                targets: [
                    TestStandardTarget(
                        "FrameworkTarget",
                        type: .framework,
                        buildPhases: [
                            TestResourcesBuildPhase([
                                TestBuildFile("Main.storyboard"),
                            ]),
                        ]
                    ),
                ])

            let core = try await getCore()
            let tester = try await BuildOperationTester(core, testProject, simulated: false)
            let SRCROOT = tester.workspace.projects[0].sourceRoot

            try await tester.fs.writeStoryboard(SRCROOT.join("Main.storyboard"), .iOS)

            try await tester.checkBuild(parameters: BuildParameters(configuration: "Debug", overrides: ["CCHROOT": tmpDir.join("cchroot").str]), runDestination: .macOS) { results in
                results.checkTaskExists(.matchRuleType("CompileStoryboard"))
                results.checkRemark(.prefix("caching result"))
                results.checkNoErrors()
            }

            try await tester.checkBuild(runDestination: .macOS, buildCommand: BuildCommand.cleanBuildFolder(style: .regular), body: { _ in })

            try await tester.checkBuild(parameters: BuildParameters(configuration: "Debug", overrides: ["CCHROOT": tmpDir.join("cchroot").str]), runDestination: .macOS) { results in
                results.checkTaskExists(.matchRuleType("CompileStoryboard"))
                results.checkRemark(.prefix("replaying cache hit"))
                results.checkNoErrors()
            }

            try await tester.checkBuild(runDestination: .macOS, buildCommand: BuildCommand.cleanBuildFolder(style: .regular), body: { _ in })

            try localFS.append(SRCROOT.join("Main.storyboard"), contents: " ")

            try await tester.checkBuild(parameters: BuildParameters(configuration: "Debug", overrides: ["CCHROOT": tmpDir.join("cchroot").str]), runDestination: .macOS) { results in
                results.checkTaskExists(.matchRuleType("CompileStoryboard"))
                results.checkRemark(.prefix("caching result"))
                results.checkNoErrors()
            }

            try await tester.checkBuild(runDestination: .macOS, buildCommand: BuildCommand.cleanBuildFolder(style: .regular), body: { _ in })

            try await tester.fs.writeStoryboard(SRCROOT.join("Main.storyboard"), .iOS)

            try await tester.checkBuild(parameters: BuildParameters(configuration: "Debug", overrides: ["CCHROOT": tmpDir.join("cchroot").str]), runDestination: .macOS) { results in
                results.checkTaskExists(.matchRuleType("CompileStoryboard"))
                results.checkRemark(.prefix("replaying cache hit"))
                results.checkNoErrors()
            }
        }
    }

    @Test(.requireSDKs(.macOS), .requireHostOS(.macOS))
    func assetCatalogCachingBasics() async throws {
        try await withTemporaryDirectory { tmpDir in
            let testProject = TestProject(
                "aProject",
                sourceRoot: tmpDir,
                groupTree: TestGroup(
                    "SomeFiles",
                    children: [
                        TestFile("Assets.xcassets"),
                    ]),
                buildConfigurations: [
                    TestBuildConfiguration(
                        "Debug",
                        buildSettings: [
                            "SDKROOT": "macosx",
                            "CODE_SIGNING_ALLOWED": "NO",
                            "GENERATE_INFOPLIST_FILE": "YES",
                            "PRODUCT_NAME": "$(TARGET_NAME)",
                            "VERSIONING_SYSTEM": "apple-generic",
                            "DSTROOT": tmpDir.join("dstroot").str,
                            "ENABLE_GENERIC_TASK_CACHING": "YES",
                            "GENERIC_TASK_CACHE_ENABLE_DIAGNOSTIC_REMARKS": "YES",
                        ]),
                ],
                targets: [
                    TestStandardTarget(
                        "FrameworkTarget",
                        type: .framework,
                        buildPhases: [
                            TestResourcesBuildPhase([
                                TestBuildFile("Assets.xcassets"),
                            ]),
                        ]
                    ),
                ])

            let core = try await getCore()
            let tester = try await BuildOperationTester(core, testProject, simulated: false)
            let SRCROOT = tester.workspace.projects[0].sourceRoot
            try await localFS.writeAssetCatalog(SRCROOT.join("Assets.xcassets"))

            try await tester.checkBuild(parameters: BuildParameters(configuration: "Debug", overrides: ["CCHROOT": tmpDir.join("cchroot").str]), runDestination: .macOS) { results in
                results.checkTaskExists(.matchRuleType("CompileAssetCatalogVariant"))
                results.checkRemark(.prefix("caching result"))
                results.checkNoErrors()
            }

            try await tester.checkBuild(runDestination: .macOS, buildCommand: BuildCommand.cleanBuildFolder(style: .regular), body: { _ in })

            try await tester.checkBuild(parameters: BuildParameters(configuration: "Debug", overrides: ["CCHROOT": tmpDir.join("cchroot").str]), runDestination: .macOS) { results in
                results.checkTaskExists(.matchRuleType("CompileAssetCatalogVariant"))
                results.checkRemark(.prefix("replaying cache hit"))
                results.checkNoErrors()
            }

            try await tester.checkBuild(runDestination: .macOS, buildCommand: BuildCommand.cleanBuildFolder(style: .regular), body: { _ in })

            try localFS.write(SRCROOT.join("Assets.xcassets/foo.txt"), contents: "Foo")

            try await tester.checkBuild(parameters: BuildParameters(configuration: "Debug", overrides: ["CCHROOT": tmpDir.join("cchroot").str]), runDestination: .macOS) { results in
                results.checkTaskExists(.matchRuleType("CompileAssetCatalogVariant"))
                results.checkRemark(.prefix("caching result"))
                results.checkNoErrors()
            }

            try await tester.checkBuild(runDestination: .macOS, buildCommand: BuildCommand.cleanBuildFolder(style: .regular), body: { _ in })

            try localFS.remove(SRCROOT.join("Assets.xcassets/foo.txt"))

            try await tester.checkBuild(parameters: BuildParameters(configuration: "Debug", overrides: ["CCHROOT": tmpDir.join("cchroot").str]), runDestination: .macOS) { results in
                results.checkTaskExists(.matchRuleType("CompileAssetCatalogVariant"))
                results.checkRemark(.prefix("replaying cache hit"))
                results.checkNoErrors()
            }
        }
    }

    @Test(.requireSDKs(.macOS), .requireHostOS(.macOS), arguments: [false, true])
    func sandboxDirectoryCleanup(preserveSandboxDirectory: Bool) async throws {
        try await withTemporaryDirectory { tmpDir in
            let sandboxRoot = tmpDir.join("sandbox")
            let testProject = TestProject(
                "aProject",
                sourceRoot: tmpDir,
                groupTree: TestGroup(
                    "SomeFiles",
                    children: [
                        TestFile("Assets.xcassets"),
                    ]),
                buildConfigurations: [
                    TestBuildConfiguration(
                        "Debug",
                        buildSettings: [
                            "SDKROOT": "macosx",
                            "CODE_SIGNING_ALLOWED": "NO",
                            "GENERATE_INFOPLIST_FILE": "YES",
                            "PRODUCT_NAME": "$(TARGET_NAME)",
                            "VERSIONING_SYSTEM": "apple-generic",
                            "DSTROOT": tmpDir.join("dstroot").str,
                            "ENABLE_GENERIC_TASK_CACHING": "YES",
                            "GENERIC_TASK_CACHE_ENABLE_DIAGNOSTIC_REMARKS": "YES",
                            "GENERIC_TASK_CACHE_PRESERVE_SANDBOX_DIR": preserveSandboxDirectory ? "YES" : "NO",
                            "TEMP_SANDBOX_DIR": sandboxRoot.str,
                        ]),
                ],
                targets: [
                    TestStandardTarget(
                        "FrameworkTarget",
                        type: .framework,
                        buildPhases: [
                            TestResourcesBuildPhase([
                                TestBuildFile("Assets.xcassets"),
                            ]),
                        ]
                    ),
                ])

            let core = try await getCore()
            let tester = try await BuildOperationTester(core, testProject, simulated: false)
            let SRCROOT = tester.workspace.projects[0].sourceRoot
            try await localFS.writeAssetCatalog(SRCROOT.join("Assets.xcassets"))

            try await tester.checkBuild(parameters: BuildParameters(configuration: "Debug", overrides: ["CCHROOT": tmpDir.join("cchroot").str]), runDestination: .macOS) { results in
                results.checkTaskExists(.matchRuleType("CompileAssetCatalogVariant"))
                results.checkRemark(.prefix("caching result"))
                if preserveSandboxDirectory {
                    results.checkRemark(.prefix("preserving sandbox directory: \(sandboxRoot.str)"))
                }
                results.checkNoWarnings()
                results.checkNoErrors()
            }

            let sandboxContents = try localFS.listdir(sandboxRoot)
            if preserveSandboxDirectory {
                #expect(!sandboxContents.isEmpty)
            } else {
                #expect(sandboxContents.isEmpty)
            }
        }
    }

    @Test(.requireSDKs(.macOS), .requireHostOS(.macOS))
    func repeatedReplay() async throws {
        try await withTemporaryDirectory { tmpDir in
            let testProject = TestProject(
                "aProject",
                sourceRoot: tmpDir,
                groupTree: TestGroup(
                    "SomeFiles",
                    children: [
                        TestFile("Assets.xcassets"),
                    ]),
                buildConfigurations: [
                    TestBuildConfiguration(
                        "Debug",
                        buildSettings: [
                            "SDKROOT": "macosx",
                            "CODE_SIGNING_ALLOWED": "NO",
                            "GENERATE_INFOPLIST_FILE": "YES",
                            "PRODUCT_NAME": "$(TARGET_NAME)",
                            "VERSIONING_SYSTEM": "apple-generic",
                            "DSTROOT": tmpDir.join("dstroot").str,
                            "ENABLE_GENERIC_TASK_CACHING": "YES",
                            "GENERIC_TASK_CACHE_ENABLE_DIAGNOSTIC_REMARKS": "YES",
                            "COMPILATION_CACHE_LIMIT_SIZE": "1"
                        ]),
                ],
                targets: [
                    TestStandardTarget(
                        "FrameworkTarget",
                        type: .framework,
                        buildPhases: [
                            TestResourcesBuildPhase([
                                TestBuildFile("Assets.xcassets"),
                            ]),
                        ]
                    ),
                ])

            let core = try await getCore()
            let tester = try await BuildOperationTester(core, testProject, simulated: false)
            let SRCROOT = tester.workspace.projects[0].sourceRoot
            try await localFS.writeAssetCatalog(SRCROOT.join("Assets.xcassets"))

            // Repeated replay of the task in incremental builds should successfully place outputs
            try await tester.checkBuild(parameters: BuildParameters(configuration: "Debug", overrides: ["CCHROOT": tmpDir.join("cchroot").str]), runDestination: .macOS) { results in
                results.checkTaskExists(.matchRuleType("CompileAssetCatalogVariant"))
                results.checkRemark(.prefix("caching result"))
                results.checkNoErrors()
            }

            try tester.fs.touch(SRCROOT.join("Assets.xcassets"))

            try await tester.checkBuild(parameters: BuildParameters(configuration: "Debug", overrides: ["CCHROOT": tmpDir.join("cchroot").str]), runDestination: .macOS) { results in
                results.checkTaskExists(.matchRuleType("CompileAssetCatalogVariant"))
                results.checkRemark(.prefix("replaying cache hit"))
                results.checkNoErrors()
            }

            try tester.fs.touch(SRCROOT.join("Assets.xcassets"))

            try await tester.checkBuild(parameters: BuildParameters(configuration: "Debug", overrides: ["CCHROOT": tmpDir.join("cchroot").str]), runDestination: .macOS) { results in
                results.checkTaskExists(.matchRuleType("CompileAssetCatalogVariant"))
                results.checkRemark(.prefix("replaying cache hit"))
                results.checkNoErrors()
            }
        }
    }

    @Test(.requireSDKs(.macOS), .requireHostOS(.macOS))
    func replayReplacesExistingOutputs() async throws {
        try await withTemporaryDirectory { tmpDir in
            let testProject = TestProject(
                "aProject",
                sourceRoot: tmpDir,
                groupTree: TestGroup(
                    "SomeFiles",
                    children: [
                        TestFile("Assets.xcassets"),
                    ]),
                buildConfigurations: [
                    TestBuildConfiguration(
                        "Debug",
                        buildSettings: [
                            "SDKROOT": "macosx",
                            "CODE_SIGNING_ALLOWED": "NO",
                            "GENERATE_INFOPLIST_FILE": "YES",
                            "PRODUCT_NAME": "$(TARGET_NAME)",
                            "VERSIONING_SYSTEM": "apple-generic",
                            "DSTROOT": tmpDir.join("dstroot").str,
                            "ENABLE_GENERIC_TASK_CACHING": "YES",
                            "GENERIC_TASK_CACHE_ENABLE_DIAGNOSTIC_REMARKS": "YES",
                        ]),
                ],
                targets: [
                    TestStandardTarget(
                        "FrameworkTarget",
                        type: .framework,
                        buildPhases: [
                            TestResourcesBuildPhase([
                                TestBuildFile("Assets.xcassets"),
                            ]),
                        ]
                    ),
                ])

            let core = try await getCore()
            let tester = try await BuildOperationTester(core, testProject, simulated: false)
            let SRCROOT = tester.workspace.projects[0].sourceRoot
            try await localFS.writeAssetCatalog(SRCROOT.join("Assets.xcassets"))

            var outputFiles: [Path] = []
            try await tester.checkBuild(parameters: BuildParameters(configuration: "Debug", overrides: ["CCHROOT": tmpDir.join("cchroot").str]), runDestination: .macOS) { results in
                outputFiles = results.getTasks(.matchRuleType("CompileAssetCatalogVariant")).flatMap { $0.outputPaths }.filter { $0.basename.hasPrefix("assetcatalog_generated_info.plist") }
                results.checkRemark(.prefix("caching result"))
                results.checkNoErrors()
            }
            #expect(!outputFiles.isEmpty)

            // Replace the outputs with symlinks to a file outside the build. Replaying the cached result must replace the symlinks rather than write through them.
            let victim = tmpDir.join("victim.txt")
            try localFS.write(victim, contents: "victim")
            for file in outputFiles {
                try localFS.remove(file)
                try localFS.symlink(file, target: victim)
            }

            try tester.fs.touch(SRCROOT.join("Assets.xcassets"))

            try await tester.checkBuild(parameters: BuildParameters(configuration: "Debug", overrides: ["CCHROOT": tmpDir.join("cchroot").str]), runDestination: .macOS) { results in
                results.checkTaskExists(.matchRuleType("CompileAssetCatalogVariant"))
                results.checkRemark(.prefix("replaying cache hit"))
                results.checkNoErrors()
            }

            #expect(try localFS.read(victim) == "victim")
            for file in outputFiles {
                #expect(!localFS.isSymlink(file))
                #expect(localFS.exists(file))
            }
        }
    }

    @Test(.requireSDKs(.iOS), .requireHostOS(.macOS))
    func cacheHitVerification() async throws {
        try await withTemporaryDirectory { tmpDir in
            let testProject = TestProject(
                "aProject",
                sourceRoot: tmpDir,
                groupTree: TestGroup(
                    "SomeFiles",
                    children: [
                        TestFile("Main.storyboard"),
                    ]),
                buildConfigurations: [
                    TestBuildConfiguration(
                        "Debug",
                        buildSettings: [
                            "SDKROOT": "iphoneos",
                            "CODE_SIGNING_ALLOWED": "NO",
                            "GENERATE_INFOPLIST_FILE": "YES",
                            "PRODUCT_NAME": "$(TARGET_NAME)",
                            "VERSIONING_SYSTEM": "apple-generic",
                            "DSTROOT": tmpDir.join("dstroot").str,
                            "ENABLE_GENERIC_TASK_CACHING": "YES",
                            "GENERIC_TASK_CACHE_ENABLE_DIAGNOSTIC_REMARKS": "YES",
                        ]),
                ],
                targets: [
                    TestStandardTarget(
                        "FrameworkTarget",
                        type: .framework,
                        buildPhases: [
                            TestResourcesBuildPhase([
                                TestBuildFile("Main.storyboard"),
                            ]),
                        ]
                    ),
                ])

            let core = try await getCore()
            let tester = try await BuildOperationTester(core, testProject, simulated: false)
            let SRCROOT = tester.workspace.projects[0].sourceRoot
            try await tester.fs.writeStoryboard(SRCROOT.join("Main.storyboard"), .iOS)

            try await tester.checkBuild(parameters: BuildParameters(configuration: "Debug", overrides: ["CCHROOT": tmpDir.join("cchroot").str]), runDestination: .macOS) { results in
                results.checkTaskExists(.matchRuleType("CompileStoryboard"))
                results.checkRemark(.prefix("caching result"))
                results.checkNoErrors()
            }

            try await tester.checkBuild(runDestination: .macOS, buildCommand: BuildCommand.cleanBuildFolder(style: .regular), body: { _ in })

            try await tester.checkBuild(parameters: BuildParameters(configuration: "Debug", overrides: ["CCHROOT": tmpDir.join("cchroot").str, "GENERIC_TASK_CACHE_VERIFY_CACHE_HITS": "YES"]), runDestination: .macOS) { results in
                results.checkTaskExists(.matchRuleType("CompileStoryboard"))
                results.checkRemark(.prefix("verifying cache hit"))
                results.checkRemark(.prefix("executing underlying task"))
                results.checkRemark(.prefix("verified cache hit"))
                #expect(!results.checkRemark(.prefix("replaying cache hit"), failIfNotFound: false))
                #expect(!results.checkRemark(.prefix("caching result"), failIfNotFound: false))
                results.checkNoErrors()
            }
        }
    }

    enum RelocatableTool: String, CaseIterable, CustomTestStringConvertible {
        case actool
        case ibtool
        case realitytool

        var testDescription: String { rawValue }

        var fileName: String {
            switch self {
            case .actool: "Assets.xcassets"
            case .ibtool: "Main.storyboard"
            case .realitytool: "Reality.rkassets"
            }
        }

        var ruleType: String {
            switch self {
            case .actool: "CompileAssetCatalogVariant"
            case .ibtool: "CompileStoryboard"
            case .realitytool: "RealityAssetsCompile"
            }
        }

        var sdkRoot: String {
            switch self {
            case .actool, .realitytool: "macosx"
            case .ibtool: "iphoneos"
            }
        }

        func writeInput(at path: Path, fs: any FSProxy) async throws {
            switch self {
            case .actool: try await fs.writeAssetCatalog(path)
            case .ibtool: try await fs.writeStoryboard(path, .iOS)
            case .realitytool: try fs.createDirectory(path, recursive: true)
            }
        }
    }

    private func makeTester(_ tool: RelocatableTool, at checkoutRoot: Path, settings: [String: String] = [:], additionalArgs: [String]? = nil, prebuildPhases: [any TestBuildPhase] = [], customTasks: [TestCustomTask] = [], inMemory: Int = 1) async throws -> BuildOperationTester {
        let testProject = TestProject(
            "aProject",
            sourceRoot: checkoutRoot,
            groupTree: TestGroup(
                "SomeFiles",
                children: [
                    TestFile(tool.fileName),
                ]),
            buildConfigurations: [
                TestBuildConfiguration(
                    "Debug",
                    buildSettings: [
                        "SDKROOT": tool.sdkRoot,
                        "CODE_SIGNING_ALLOWED": "NO",
                        "GENERATE_INFOPLIST_FILE": "YES",
                        "PRODUCT_NAME": "$(TARGET_NAME)",
                        "VERSIONING_SYSTEM": "apple-generic",
                        "DSTROOT": checkoutRoot.join("dstroot").str,
                        "ENABLE_GENERIC_TASK_CACHING": "YES",
                        "GENERIC_TASK_CACHE_ENABLE_DIAGNOSTIC_REMARKS": "YES",
                    ].addingContents(of: settings)),
            ],
            targets: [
                TestStandardTarget(
                    "FrameworkTarget",
                    type: .framework,
                    buildPhases: prebuildPhases + [
                        TestResourcesBuildPhase([
                            TestBuildFile(tool.fileName, additionalArgs: additionalArgs),
                        ]),
                    ],
                    customTasks: customTasks
                ),
            ])
        let tester = try await BuildOperationTester(getCore(), testProject, simulated: false, buildDescriptionMaxCacheSize: (inMemory: inMemory, onDisk: 1))
        try await tool.writeInput(at: tester.workspace.projects[0].sourceRoot.join(tool.fileName), fs: localFS)
        return tester
    }

    @Test(.requireSDKs(.macOS, .iOS), .requireHostOS(.macOS), arguments: RelocatableTool.allCases)
    func cacheHitsAreRelocatable(tool: RelocatableTool) async throws {
        try await withTemporaryDirectory { tmpDir in
            let cchroot = tmpDir.join("cchroot")
            let firstTester = try await makeTester(tool, at: tmpDir.join("checkout1"))
            try await firstTester.checkBuild(parameters: BuildParameters(configuration: "Debug", overrides: ["CCHROOT": cchroot.str]), runDestination: .macOS) { results in
                results.checkTaskExists(.matchRuleType(tool.ruleType))
                results.checkRemark(.prefix("caching result"))
                results.checkNoErrors()
            }

            let secondTester = try await makeTester(tool, at: tmpDir.join("checkout2"))
            var replayedOutputs: [Path] = []
            try await secondTester.checkBuild(parameters: BuildParameters(configuration: "Debug", overrides: ["CCHROOT": cchroot.str]), runDestination: .macOS) { results in
                replayedOutputs = results.getTasks(.matchRuleType(tool.ruleType)).flatMap { $0.outputPaths }
                results.checkRemark(.prefix("replaying cache hit"))
                #expect(!results.checkRemark(.prefix("caching result"), failIfNotFound: false))
                results.checkNoErrors()
            }

            #expect(!replayedOutputs.isEmpty)
            for output in replayedOutputs {
                #expect(tmpDir.join("checkout2").isAncestor(of: output))
                #expect(localFS.exists(output))
            }
        }
    }

    @Test(.requireSDKs(.macOS), .requireHostOS(.macOS))
    func relativeCompilerPaths() async throws {
        let compiler = try await actoolPath
        try await withTemporaryDirectory { tmpDir in
            let parameters = BuildParameters(configuration: "Debug", overrides: ["CCHROOT": tmpDir.join("cchroot").str, "ASSETCATALOG_EXEC": "Tools/actool"])
            for name in ["first", "second"] {
                let root = tmpDir.join(name)
                let tester = try await makeTester(.actool, at: root)
                try localFS.symlink(root.join("Tools"), target: compiler.dirname)
                try await tester.checkBuild(parameters: parameters, runDestination: .macOS) { results in
                    results.checkRemark(.prefix("caching result"))
                    results.checkNoErrors()
                }
            }
        }
    }

    @Test(.requireSDKs(.macOS, .iOS), .requireHostOS(.macOS), arguments: [RelocatableTool.actool, .ibtool], [false, true])
    func translationEdits(tool: RelocatableTool, joined: Bool) async throws {
        try await withTemporaryDirectory { root in
            let parameters = BuildParameters(configuration: "Debug", overrides: ["CCHROOT": root.join("cchroot").str])
            let settings: [String: String]
            if tool == .ibtool {
                settings = ["IBSC_OTHER_FLAGS": ["--import-strings-file", "Linked/Alias.strings"].joined(separator: joined ? "=" : " ")]
            } else {
                settings = ["ASSETCATALOG_OTHER_FLAGS": ["--sticker-pack-strings-file", "Pack:en:Translation.strings"].joined(separator: joined ? "=" : " ")]
            }
            let tester = try await makeTester(tool, at: root, settings: settings)
            if tool == .ibtool {
                try localFS.symlink(root.join("Linked"), target: Path("."))
                try localFS.symlink(root.join("Alias.strings"), target: Path("Translation.strings"))
            }
            let translation = root.join("Translation.strings")
            try localFS.write(translation, contents: ByteString(try #require("/* Original */".data(using: .utf16))))
            try await tester.checkBuild(parameters: parameters, runDestination: .macOS, persistent: true) { results in
                results.checkRemark(.prefix("caching result"))
                if tool == .ibtool {
                    results.checkTask(.matchRuleType(tool.ruleType)) { task in
                        #expect(task.inputPaths.contains(root.join("Linked/Alias.strings")))
                    }
                }
                results.checkNoErrors()
            }
            try localFS.write(translation, contents: ByteString(try #require("/* Edited */".data(using: .utf16))))
            try await tester.checkBuild(parameters: parameters, runDestination: .macOS, persistent: true) { results in
                #expect(results.buildDescriptionInfo.source == .inMemoryCache)
                results.checkTaskExists(.matchRuleType(tool.ruleType))
                results.checkRemark(.prefix("caching result"))
                results.checkNoErrors()
            }
        }
    }

    @Test(.requireSDKs(.iOS), .requireHostOS(.macOS), .userDefaults(["PerformOwnershipAnalysis": "1"]))
    func generatedStoryboardTranslation() async throws {
        try await withTemporaryDirectory { root in
            let script = TestShellScriptBuildPhase(
                name: "Generate directory", originalObjectID: "Script",
                contents: "rm Generated/Work && mkdir -p Generated/Work", outputs: ["$(SRCROOT)/Generated/Work"])
            let translation = TestCustomTask(
                commandLine: ["/bin/sh", "-c", #"mkdir -p Generated && printf '\376\377' > Generated/Translation.strings"#],
                environment: [:], workingDirectory: root.str, executionDescription: "Generate translation",
                inputs: [], outputs: ["$(SRCROOT)/Generated/Translation.strings"], enableSandboxing: false, preparesForIndexing: false)
            let tester = try await makeTester(.ibtool, at: root, settings: ["ALLOW_DISJOINTED_DIRECTORIES_AS_DEPENDENCIES": "YES"], additionalArgs: ["--import-strings-file", "Generated/Work/../Translation.strings"], prebuildPhases: [script], customTasks: [translation])
            try localFS.createDirectory(root.join("Generated/Old/Work"), recursive: true)
            try localFS.symlink(root.join("Generated/Work"), target: Path("Old/Work"))
            let parameters = BuildParameters(configuration: "Debug", overrides: ["CCHROOT": root.join("cchroot").str])
            try await tester.checkBuild(parameters: parameters, runDestination: .macOS, persistent: true) { results in
                try results.checkTask(.matchRuleType("CompileStoryboard")) { task in
                    let inputs = try #require(results.manifest?.commandDefinitions[task.identifier.rawValue]?.dictValue?["inputs"]?.arrayValue)
                    #expect(inputs.contains(.plString(root.join("Generated/Work").withTrailingSlash.str)))
                    try results.checkTaskFollows(task, .matchRuleType("PhaseScriptExecution"))
                    try results.checkTaskFollows(task, .matchRuleType("CustomTask"))
                }
                #expect(!results.checkRemark(.prefix("caching result"), failIfNotFound: false))
                results.checkNoErrors()
            }
            try await tester.checkBuild(parameters: parameters, runDestination: .macOS, persistent: true) { results in
                #expect(results.buildDescriptionInfo.source == .inMemoryCache)
                results.checkNoErrors()
            }
        }
    }

    @Test(.requireSDKs(.iOS), .requireHostOS(.macOS), .userDefaults(["PerformOwnershipAnalysis": "1"]), arguments: [false, true])
    func generatedStoryboardBundles(directoryTrees: Bool) async throws {
        try await withTemporaryDirectory { temporary in
            let root = temporary.join("Project")
            let outputs = ["Owned", "Support.bundle", "Generated/Work", "GeneratedAlias", "Parts.bundle/Contents/Info.plist", "Parts.bundle/Contents/MacOS/Parts"]
            let script = TestShellScriptBuildPhase(
                name: "Generate bundles", originalObjectID: "Script",
                contents: "rm Owned/Current && mkdir -p Owned/Current Owned/Work Owned/Inner.bundle Support.bundle/Contents Generated/Work Parts.bundle/Contents/MacOS && touch Parts.bundle/Contents/Info.plist Parts.bundle/Contents/MacOS/Parts && ln -s Support.bundle/Contents GeneratedAlias",
                outputs: outputs.map { "$(SRCROOT)/\($0)" })
            let generated = "Generated/Other.bundle/Contents/Info.plist"
            let cold = "Cold.bundle/Contents/Info.plist"
            let other = TestCustomTask(
                commandLine: ["/bin/sh", "-c", "mkdir -p Generated/Other.bundle/Contents Cold.bundle/Contents && touch \(generated) \(cold) Unrelated"], environment: [:], workingDirectory: root.str,
                executionDescription: "Generate Info.plist", inputs: [], outputs: ["$(SRCROOT)/\(generated)", "$(SRCROOT)/\(cold)", "$(SRCROOT)/Unrelated"],
                enableSandboxing: false, preparesForIndexing: false)
            let settings = ["ALLOW_DISJOINTED_DIRECTORIES_AS_DEPENDENCIES": directoryTrees ? "YES" : "NO", "OBJROOT": temporary.join("Objects").str, "SYMROOT": temporary.join("Products").str]
            let args = [
                "Support.bundle/Contents/..", "Generated/Work/../Other.bundle", "Alias/..",
                "GeneratedAlias/..", "Owned/Current/..", "Owned/Work/../Inner.bundle", "Cold.bundle/Contents/..",
            ].flatMap { ["--bundle", $0] }
            let tester = try await makeTester(.ibtool, at: root, settings: settings, additionalArgs: args, prebuildPhases: [script], customTasks: [other], inMemory: 0)
            try localFS.createDirectory(root.join("Owned"))
            try localFS.symlink(root.join("Owned/Current"), target: Path("../Owned"))
            let alias = root.join("Alias")
            for destination in ["Support.bundle/Contents", "Parts.bundle/Contents"] {
                if localFS.isSymlink(alias) {
                    try localFS.remove(alias)
                }
                try localFS.createDirectory(root.join(destination), recursive: true)
                try localFS.symlink(alias, target: Path(destination))
                try await tester.checkBuildDescription(BuildParameters(configuration: "Debug"), runDestination: .macOS, persistent: true) { results in
                    #expect(results.buildDescriptionInfo.source == .new)
                    try results.checkTask(.matchRuleType("CompileStoryboard")) { task in
                        let inputs = try #require(results.manifest?.commandDefinitions[task.identifier.rawValue]?.dictValue?["inputs"]?.arrayValue)
                        for path in outputs {
                            let expected = !path.hasPrefix("Parts.bundle/") || destination.hasPrefix("Parts.bundle/")
                            let output = directoryTrees ? root.join(path).withTrailingSlash : root.join(path)
                            #expect(inputs.contains(.plString(output.str)) == expected)
                        }
                        #expect(inputs.contains(.plString(root.join(generated).str)))
                        #expect(inputs.contains(.plString(root.join(cold).str)))
                        #expect(!inputs.contains(.plString(root.join("Unrelated").str)))
                        try results.checkTask(.matchRuleType("LinkStoryboards")) { link in
                            let linked = try #require(results.manifest?.commandDefinitions[link.identifier.rawValue]?.dictValue?["outputs"]?.arrayValue)
                            #expect(!inputs.contains(where: linked.contains))
                        }
                    }
                    results.checkNoErrors()
                }
            }
        }
    }

    @Test(.requireSDKs(.macOS), .requireHostOS(.macOS))
    func assetCatalogInputThroughOutputDirectory() async throws {
        try await withTemporaryDirectory { root in
            let variants = ["thinned", "unthinned"]
            let flags = variants.map { "--sticker-pack-strings-file Pack:en:$(TARGET_TEMP_DIR)/assetcatalog_output/\($0)/../\($0).strings" }
            let tester = try await makeTester(.actool, at: root, settings: ["ASSETCATALOG_OTHER_FLAGS": flags.joined(separator: " ")])
            try await tester.checkBuildDescription(BuildParameters(configuration: "Debug"), runDestination: .macOS) { results in
                var inputs = [PropertyListItem]()
                var outputs = [PropertyListItem]()
                for variant in variants {
                    try results.checkTask(.matchRulePattern(["CompileAssetCatalogVariant", .equal(variant), .anySequence])) { task in
                        let command = try #require(results.manifest?.commandDefinitions[task.identifier.rawValue]?.dictValue)
                        inputs += try #require(command["inputs"]?.arrayValue)
                        outputs += try #require(command["outputs"]?.arrayValue)
                    }
                }
                #expect(!inputs.contains(where: outputs.contains))
                results.checkNoErrors()
            }
        }
    }

    @Test(.requireSDKs(.iOS), .requireHostOS(.macOS), .userDefaults(["PerformOwnershipAnalysis": "1"]), arguments: [false, true], [false, true])
    func validateStoryboardTranslation(ownsDirectory: Bool, directoryTrees: Bool) async throws {
        try await withTemporaryDirectory { root in
            let script = TestShellScriptBuildPhase(
                name: "Generate translation", originalObjectID: "Script",
                contents: #"mkdir -p "$DERIVED_SOURCES_DIR/Generated/Work" && printf '\376\377' > "$DERIVED_SOURCES_DIR/Generated/Translation.strings""#,
                outputs: [ownsDirectory ? "$(DERIVED_SOURCES_DIR)/Generated" : "$(DERIVED_SOURCES_DIR)/Generated/Work"])
            let settings = ["IBSC_OTHER_FLAGS": "--import-strings-file $(DERIVED_SOURCES_DIR)/Generated/Work/../Translation.strings", "VALIDATE_DEPENDENCIES": "YES_ERROR", "ALLOW_DISJOINTED_DIRECTORIES_AS_DEPENDENCIES": directoryTrees ? "YES" : "NO"]
            let tester = try await makeTester(.ibtool, at: root, settings: settings, prebuildPhases: [script])
            let parameters = BuildParameters(configuration: "Debug", overrides: ["CCHROOT": root.join("cchroot").str])
            try await tester.checkBuild(parameters: parameters, runDestination: .macOS) { results in
                results.checkTask(.matchRuleType("CompileStoryboard")) { task in
                    if ownsDirectory {
                        results.checkNoErrors()
                    } else {
                        results.checkTaskResult(task, expected: .failedSetup)
                        results.checkError(.and(.contains("Missing creator task for input node"), .contains("DerivedSources/Generated/Translation.strings")))
                    }
                }
            }
        }
    }

    @Test(.requireSDKs(.iOS), .requireHostOS(.macOS))
    func scriptRetargetsStoryboardTranslation() async throws {
        try await withTemporaryDirectory { root in
            let script = TestShellScriptBuildPhase(
                name: "Switch translation", originalObjectID: "Script",
                contents: "rm Generated/Current && ln -s New/Work Generated/Current",
                inputs: ["$(SRCROOT)/Generated/New/Translation.strings"],
                outputs: ["$(SRCROOT)/Generated/Current"], alwaysOutOfDate: true)
            let translation = TestCustomTask(
                commandLine: ["/bin/sh", "-c", #"printf '\376\377' > Generated/New/Translation.strings"#],
                environment: [:], workingDirectory: root.str, executionDescription: "Generate translation",
                inputs: [], outputs: ["$(SRCROOT)/Generated/New/Translation.strings"], enableSandboxing: false, preparesForIndexing: false)
            let tester = try await makeTester(.ibtool, at: root, additionalArgs: ["--import-strings-file", "Generated/Current/../Translation.strings"], prebuildPhases: [script], customTasks: [translation])
            let parameters = BuildParameters(configuration: "Debug", overrides: ["CCHROOT": root.join("cchroot").str])
            try localFS.createDirectory(root.join("Generated/Old/Work"), recursive: true)
            try localFS.createDirectory(root.join("Generated/New/Work"), recursive: true)
            try localFS.symlink(root.join("Generated/Current"), target: Path("Old/Work"))
            try localFS.write(root.join("Generated/Old/Translation.strings"), contents: "Invalid strings file")
            try await tester.checkBuild(parameters: parameters, runDestination: .macOS, persistent: true) { results in
                results.checkTaskExists(.matchRuleType("PhaseScriptExecution"))
                try results.checkTask(.matchRuleType("CompileStoryboard")) { task in
                    try results.checkTaskFollows(task, .matchRuleType("CustomTask"))
                }
                results.checkNoErrors()
            }
        }
    }

    @Test(.requireSDKs(.iOS), .requireHostOS(.macOS))
    func storyboardInputThroughSymlink() async throws {
        try await withTemporaryDirectory { root in
            let parameters = BuildParameters(configuration: "Debug", overrides: ["CCHROOT": root.join("cchroot").str])
            let operand = "Links/Shared/..//Alias.strings"
            let tester = try await makeTester(.ibtool, at: root, additionalArgs: ["--import-strings-file=\(operand)"], inMemory: 0)
            try localFS.createDirectory(root.join("Subdirectory"))
            try localFS.createDirectory(root.join("Links"))
            try localFS.symlink(root.join("Links/Shared"), target: Path("../Subdirectory"))
            try localFS.symlink(root.join("Alias.strings"), target: Path("Translation.strings"))
            let translation = root.join("Translation.strings")
            try localFS.write(translation, contents: ByteString(try #require("/* First */".data(using: .utf16))))
            try localFS.setFileTimestamp(translation, timestamp: 1_700_000_000)
            let descriptionID = try await tester.checkBuild(parameters: parameters, runDestination: .macOS, persistent: true) { results in
                results.checkTaskExists(.matchRuleType("CompileStoryboard"))
                results.checkNoErrors()
                return results.buildDescription.ID
            }

            // The old and new translations have identical timestamps and sizes.
            let alias = root.join("Other/Alias.strings")
            try localFS.createDirectory(root.join("Other/Subdirectory"), recursive: true)
            try localFS.write(alias, contents: ByteString(try #require("/* Other */".data(using: .utf16))))
            try localFS.setFileTimestamp(alias, timestamp: 1_700_000_000)
            let request = BuildRequest(parameters: parameters, buildTargets: [], continueBuildingAfterErrors: false, useParallelTargets: true, useImplicitDependencies: true, useDryRun: false, buildDescriptionID: descriptionID)
            try await tester.checkBuild(parameters: parameters, runDestination: .macOS, operationBuildRequest: request, persistent: true) { results in
                #expect(results.buildDescriptionInfo.source == .onDiskCache)
                results.checkTask(.matchRuleType("CompileStoryboard")) { task in
                    #expect(task.commandLine.contains(.literal(ByteString(encodingAsUTF8: operand))))
                }
                results.checkNoErrors()
            } performBuild: { operation in
                try localFS.remove(root.join("Links/Shared"))
                try localFS.symlink(root.join("Links/Shared"), target: Path("../Other/Subdirectory"))
                _ = await operation.build()
            }
        }
    }
}
