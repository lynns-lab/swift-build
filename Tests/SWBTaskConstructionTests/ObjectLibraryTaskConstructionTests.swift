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

import SWBCore
import struct SWBProtocol.PlatformFilter
import SWBTaskConstruction
import SWBTestSupport
import SWBUtil

@Suite
fileprivate struct ObjectLibraryTaskConstructionTests: CoreBasedTests {
    @Test(.requireSDKs(.host))
    func objectLibraryBasics() async throws {
        let testProject = TestProject(
            "aProject",
            groupTree: TestGroup(
                "SomeFiles",
                children: [
                    TestFile("a.c"),
                    TestFile("b.c"),
                ]),
            buildConfigurations: [
                TestBuildConfiguration(
                    "Debug",
                    buildSettings: [
                        "PRODUCT_NAME": "$(TARGET_NAME)",
                        "SWIFT_EXEC": try await swiftCompilerPath.str,
                        "SWIFT_VERSION": try await swiftVersion,
                    ])
            ],
            targets: [
                TestStandardTarget(
                    "Library",
                    type: .objectLibrary,
                    buildConfigurations: [
                        TestBuildConfiguration("Debug", buildSettings: [:])
                    ],
                    buildPhases: [
                        TestSourcesBuildPhase(["a.c", "b.c"])
                    ]
                )
            ])
        let core = try await getCore()
        let tester = try TaskConstructionTester(core, testProject)

        await tester.checkBuild(BuildParameters(configuration: "Debug", overrides: [:]), runDestination: .host) { results in
            results.checkNoDiagnostics()
            results.checkTask(.matchRuleType("AssembleObjectLibrary")) { task in
                task.checkCommandLineMatches([
                    "builtin-ObjectLibraryAssembler",
                    "--linker-response-file-format",
                    .any,
                    .suffix("a.o"),
                    .suffix("b.o"),
                    "--output",
                    .suffix("Library.objlib"),
                ])
                task.checkInputs([
                    .pathPattern(.suffix("a.o")),
                    .pathPattern(.suffix("b.o")),
                    .namePattern(.any),
                    .namePattern(.any),
                ])
                task.checkOutputs([
                    .pathPattern(.suffix("Library.objlib"))
                ])
            }
        }
    }

    @Test(
        .requireSDKs(.host),
        arguments: [
            true,
            false,
        ],
    )
    func objectLibraryDoesNotProductStipTaskWhenBinaryStripInstalledProductSetOrUnset(
        isStrippingEnabled: Bool,
    ) async throws {
        let buildConfiguration = "Debug"
        let testProject = TestProject(
            "aProject",
            groupTree: TestGroup(
                "SomeFiles",
                children: [
                    TestFile("a.c"),
                    TestFile("b.c"),
                ],
            ),
            buildConfigurations: [
                TestBuildConfiguration(
                    buildConfiguration,
                    buildSettings: [
                        "PRODUCT_NAME": "$(TARGET_NAME)",
                        "SWIFT_EXEC": try await swiftCompilerPath.str,
                        "SWIFT_VERSION": try await swiftVersion,
                        "DEPLOYMENT_POSTPROCESSING": "YES",
                        "STRIP_INSTALLED_PRODUCT": (isStrippingEnabled ? "YES" : "NO"),
                    ],
                ),
            ],
            targets: [
                TestStandardTarget(
                    "Library",
                    type: .objectLibrary,
                    buildConfigurations: [
                        TestBuildConfiguration(buildConfiguration, buildSettings: [:]),
                    ],
                    buildPhases: [
                        TestSourcesBuildPhase(["a.c", "b.c"]),
                    ],
                ),
            ],
        )
        let core = try await getCore()
        let tester: TaskConstructionTester = try TaskConstructionTester(core, testProject)

        await tester.checkBuild(
            BuildParameters(configuration: buildConfiguration, overrides: [:]),
            runDestination: .host
        ) { results in
            results.checkNoDiagnostics()
            results.checkNoTask(.matchRuleType("Strip"))
        }
    }

    @Test(.requireSDKs(.host))
    func objectLibraryConsumer() async throws {
        let testWorkspace = TestWorkspace(
            "Test",
            projects: [
                TestProject(
                    "aProject",
                    groupTree: TestGroup(
                        "Sources",
                        children: [
                            TestFile("a.swift"),
                            TestFile("b.swift"),
                        ]),
                    buildConfigurations: [
                        TestBuildConfiguration(
                            "Debug",
                            buildSettings: [
                                "CODE_SIGNING_ALLOWED": "NO",
                                "PRODUCT_NAME": "$(TARGET_NAME)",
                                "SWIFT_VERSION": try await swiftVersion,
                                "SWIFT_EXEC": try await swiftCompilerPath.str,
                            ])
                    ],
                    targets: [
                        TestStandardTarget(
                            "Tool",
                            type: .commandLineTool,
                            buildPhases: [
                                TestSourcesBuildPhase([
                                    "b.swift"
                                ]),
                                TestFrameworksBuildPhase([
                                    "Library.objlib"
                                ]),
                            ],
                            dependencies: [
                                "Library"
                            ]
                        ),
                        TestStandardTarget(
                            "Library",
                            type: .objectLibrary,
                            buildPhases: [
                                TestSourcesBuildPhase([
                                    "a.swift"
                                ])
                            ]
                        ),
                    ])
            ])

        let core = try await getCore()
        let tester = try TaskConstructionTester(core, testWorkspace)

        await tester.checkBuild(BuildParameters(configuration: "Debug", overrides: [:]), runDestination: .host) { results in
            results.checkNoDiagnostics()
            results.checkTask(.matchRuleType("Ld")) { task in
                task.checkCommandLineMatches([.and(.suffix("args.resp"), .prefix("@"))])
            }
        }
    }

    @Test(.requireSDKs(.macOS))
    func installObjectLibraryWithTripleIndexedSlices() async throws {
        let project = TestProject("Project", groupTree: TestGroup("Sources", children: [TestFile("value.c")]), buildConfigurations: [
            TestBuildConfiguration("Debug", buildSettings: [
                "PRODUCT_NAME": "$(TARGET_NAME)", "CODE_SIGNING_ALLOWED": "NO",
                "USE_TRIPLE_INDEXED_SLICES": "YES", "INSTALL_MODE_FLAG": "755",
                "TARGET_TRIPLES": "arm64-apple-ios18.0-macabi",
            ]),
        ], targets: [
            TestStandardTarget("Library", type: .objectLibrary, buildConfigurations: [
                TestBuildConfiguration("Debug", buildSettings: ["TARGET_TRIPLES": "arm64-apple-macos15.0 arm64-apple-ios18.0-macabi x86_64-apple-macos15.0", "SKIP_INSTALL": "NO", "INSTALL_PATH": "/usr/local/lib"]),
            ], buildPhases: [TestSourcesBuildPhase(["value.c"])]),
            TestStandardTarget("Staged", type: .objectLibrary, buildConfigurations: [
                TestBuildConfiguration("Debug", buildSettings: ["PRODUCT_NAME": "Library", "SKIP_INSTALL": "NO", "INSTALL_PATH": "/usr/local/staged", "DONT_CREATE_BUILT_PRODUCTS_DIR_SYMLINKS": "YES", "TARGET_TRIPLES": "arm64-apple-macos15.0", "USE_TRIPLE_INDEXED_SLICES": "NO"]),
            ], buildPhases: [
                TestSourcesBuildPhase([]),
                TestCopyFilesBuildPhase([TestBuildFile(.target("Library"))], destinationSubfolder: .absolute, destinationSubpath: "$(INSTALL_PATH)", onlyForDeployment: false),
            ], dependencies: ["Library"], productReferenceName: "Library.objlib"),
            TestStandardTarget("Client", type: .staticLibrary, buildPhases: [
                TestSourcesBuildPhase([]), TestFrameworksBuildPhase([TestBuildFile(.target("Staged"))]),
            ], dependencies: ["Staged"]),
        ])
        let tester = try await TaskConstructionTester(getCore(), project)
        await tester.checkBuild(BuildParameters(action: .install, configuration: "Debug"), runDestination: .macOS, targetName: "Client", fs: localFS) { results in
            results.checkTask(.matchTargetName("Library"), .matchRuleType("SetMode")) { task in
                results.checkTaskFollows(task, .matchRuleType("AssembleObjectLibrary"))
            }
            results.checkTask(.matchTargetName("Client"), .matchRuleType("Libtool")) { task in
                task.checkCommandLineMatches([.anySequence, .suffix("/staged/Library.objlib/arm64-apple-ios-macabi/args.resp"), .anySequence])
            }
            results.checkNoTask(.matchTargetName("Library"), .matchRuleType("CreateUniversalBinary"))
            results.checkNoDiagnostics()
        }
        try await withTemporaryDirectory { root in
            let parameters = BuildParameters(action: .install, configuration: "Debug", overrides: ["DSTROOT": root.str])
            let target = try #require(tester.workspace.target(named: "Client"))
            let request = BuildRequest(parameters: parameters, buildTargets: [.init(parameters: parameters, target: target)], dependencyScope: .buildRequest, continueBuildingAfterErrors: false, useParallelTargets: true, useImplicitDependencies: true, useDryRun: false)
            for name in ["arm64-apple-macos", "arm64-apple-ios-macabi"] {
                let path = root.join("usr/local/staged/Library.objlib").join(name)
                try localFS.createDirectory(path, recursive: true)
                try localFS.write(path.join("args.resp"), contents: "value.o")
            }
            await tester.checkBuild(parameters, runDestination: .macOS, buildRequest: request, fs: localFS) { results in
                results.checkTask(.matchTargetName("Client"), .matchRuleType("Libtool")) { task in
                    task.checkCommandLineMatches([.anySequence, .suffix("/staged/Library.objlib/arm64-apple-ios-macabi/args.resp"), .anySequence])
                }
                results.checkNoDiagnostics()
            }
        }
    }

    @Test(.requireSDKs(.macOS), arguments: [DependencyScope.workspace, .buildRequest])
    func nestedObjectLibraryInputs(dependencyScope: DependencyScope) async throws {
        let settings = try await [
            "PRODUCT_NAME": "$(TARGET_NAME)",
            "CODE_SIGNING_ALLOWED": "NO",
            "BUILD_VARIANTS": "normal debug",
            "ENABLE_VARIANT_AWARE_STATIC_LINKING": "YES",
            "SWIFT_VERSION": swiftVersion,
            "SWIFT_EXEC": swiftCompilerPath.str,
            "SWIFT_ENABLE_EXPLICIT_MODULES": "NO",
            "GCC_GENERATE_DEBUGGING_SYMBOLS": "YES",
            "INVOKE_SSAF": "YES",
            "EXTRACT_SUMMARIES": "CallGraph",
            "EXCLUDED_SOURCE_FILE_NAMES[variant=debug]": "test_anchor.swift",
        ]
        let configuration = TestBuildConfiguration("Debug", buildSettings: settings)
        let project = TestProject("App", groupTree: TestGroup("Sources", children: [
            TestFile("main.c"), TestFile("libSupport.a"), TestFile("input.h"),
            TestFile("Inner.objlib", path: "/tmp/Test/Package/build/Development/Inner.objlib", fileType: "compiled.object-library", sourceTree: .absolute),
        ]), buildConfigurations: [TestBuildConfiguration("Development", buildSettings: settings)], targets: [
            TestStandardTarget("Tool", type: .commandLineTool, buildConfigurations: [
                TestBuildConfiguration("Development", buildSettings: ["EXCLUDED_SOURCE_FILE_NAMES[variant=debug]": "$(inherited) Vendor.objlib"]),
            ], buildPhases: [
                TestSourcesBuildPhase(["main.c"]),
                TestFrameworksBuildPhase([TestBuildFile(.namedReference(name: "/tmp/Test/Package/build/Development/Outer.objlib", fileTypeIdentifier: "compiled.object-library")), "libSupport.a", TestBuildFile(.file("Inner.objlib")), TestBuildFile(.target("Support"))]),
            ], dependencies: ["Outer", "Support"]),
            TestStandardTarget("Merged", type: .dynamicLibrary, buildConfigurations: [
                TestBuildConfiguration("Development", buildSettings: ["MERGE_LINKED_LIBRARIES": "YES", "EXCLUDED_SOURCE_FILE_NAMES[variant=debug]": "main.c"]),
            ], buildPhases: [TestSourcesBuildPhase(["main.c"])]),
            TestStandardTarget("NoSourcesPhase", type: .dynamicLibrary, buildConfigurations: [
                TestBuildConfiguration("Development", buildSettings: ["MERGE_LINKED_LIBRARIES": "YES"]),
            ]),
            TestStandardTarget("Selective", type: .commandLineTool, buildConfigurations: [
                TestBuildConfiguration("Development", buildSettings: ["DEPLOYMENT_LOCATION": "YES", "EXECUTABLE_NAME[arch=arm64]": "ArchOnlyName"]),
            ], buildPhases: [
                TestSourcesBuildPhase(["input.h"]), TestFrameworksBuildPhase([TestBuildFile(.target("Filtered"))]),
            ], buildRules: [
                TestBuildRule(filePattern: "*.h", script: "true", outputs: ["$(DERIVED_FILES_DIR)/$(CURRENT_VARIANT)/input.stamp"]),
            ], dependencies: ["Filtered"]),
        ])
        let package = TestPackageProject("Package", groupTree: TestGroup("Sources", children: [
            TestFile("outer.c"), TestFile("inner.swift"), TestFile("inner.c"), TestFile("only.h"),
            TestFile("Copied.objlib", fileType: "compiled.object-library", sourceTree: .buildSetting("PROJECT_DIR")),
            TestFile("Prebuilt.objlib", fileType: "compiled.object-library", sourceTree: .buildSetting("PROJECT_DIR")),
        ]), buildConfigurations: [configuration], targets: [
            TestStandardTarget("Outer", type: .objectLibrary, buildConfigurations: [
                TestBuildConfiguration("Debug", buildSettings: ["BUILD_VARIANTS": "normal", "EXECUTABLE_NAME[variant=debug]": "Missing.objlib"]),
            ], buildPhases: [
                TestSourcesBuildPhase(["outer.c"]),
                TestFrameworksBuildPhase([
                    TestBuildFile(.target("Inner")), "Prebuilt.objlib",
                    TestBuildFile(.target("Relay")), TestBuildFile(.target("Prelinked")),
                    TestBuildFile(.target("Named")), TestBuildFile(.target("Generated")), TestBuildFile(.target("Scripted")), TestBuildFile(.target("Custom")), TestBuildFile(.target("Copied")),
                    TestBuildFile(.namedReference(name: "/tmp/Test/Package/build/Development/Headers.objlib", fileTypeIdentifier: "compiled.object-library")),
                ]),
            ], dependencies: ["Inner", TestTargetDependency("Headers", buildConfigurationFilters: [.init(buildConfiguration: "Debug")]), "Relay", "Prelinked", "Named", "Generated", "Scripted", "Custom", "Copied"]),
            TestStandardTarget("Scripted", type: .objectLibrary, buildPhases: [
                TestShellScriptBuildPhase(name: "Install Objects", originalObjectID: "InstallObjects", contents: "cp -R Prebuilt.objlib \"$TARGET_BUILD_DIR/Scripted.objlib\"", outputFileLists: ["$(PROJECT_DIR)/Outputs.xcfilelist"]),
            ]),
            TestStandardTarget("Custom", type: .objectLibrary, customTasks: [
                TestCustomTask(commandLine: ["cp", "-R", "Prebuilt.objlib", "$(TARGET_BUILD_DIR)/Custom_debug.objlib"], environment: [:], workingDirectory: "$(PROJECT_DIR)", executionDescription: "Install debug objects", inputs: [], outputs: ["$(TARGET_BUILD_DIR)/Custom_debug.objlib"], enableSandboxing: false, preparesForIndexing: false),
            ]),
            TestStandardTarget("Copied", type: .objectLibrary, buildConfigurations: [
                TestBuildConfiguration("Debug", buildSettings: ["INVOKE_SSAF": "NO", "DEPLOYMENT_LOCATION": "YES", "DONT_CREATE_BUILT_PRODUCTS_DIR_SYMLINKS": "YES"]),
            ], buildPhases: [TestSourcesBuildPhase([]), TestCopyFilesBuildPhase([TestBuildFile(.file("Copied.objlib"))], destinationSubfolder: .builtProductsDir, onlyForDeployment: false)]),
            TestStandardTarget("Named", type: .objectLibrary, buildConfigurations: [
                TestBuildConfiguration("Debug", buildSettings: ["INVOKE_SSAF": "NO"]),
            ], buildPhases: [TestSourcesBuildPhase([]), TestFrameworksBuildPhase([TestBuildFile(.namedReference(name: "/tmp/Test/input.o", fileTypeIdentifier: "compiled.mach-o.objfile"))])]),
            TestStandardTarget("Generated", type: .objectLibrary, buildConfigurations: [
                TestBuildConfiguration("Debug", buildSettings: ["GENERATE_TEST_ANCHOR": "YES", "INVOKE_SSAF": "NO"]),
            ], buildPhases: [TestSourcesBuildPhase([])]),
            TestStandardTarget("Prelinked", type: .objectLibrary, buildConfigurations: [
                TestBuildConfiguration("Debug", buildSettings: ["GENERATE_TEST_ANCHOR[variant=debug]": "YES", "EXCLUDED_SOURCE_FILE_NAMES[variant=debug]": "", "GENERATE_PRELINK_OBJECT_FILE": "YES", "PRELINK_LIBS": "-lSupport", "PRELINK_TOOL": "/usr/bin/ld", "INVOKE_SSAF": "NO"]),
            ], buildPhases: [TestSourcesBuildPhase([])]),
            TestStandardTarget("Relay", type: .objectLibrary, buildConfigurations: [
                TestBuildConfiguration("Debug", buildSettings: ["INVOKE_SSAF": "NO", "BUILD_VARIANTS": "normal"]),
            ], buildPhases: [TestSourcesBuildPhase([]), TestFrameworksBuildPhase([TestBuildFile(.target("Filtered"))])], dependencies: ["Filtered"]),
            TestStandardTarget("Filtered", type: .objectLibrary, buildConfigurations: [
                TestBuildConfiguration("Debug", buildSettings: ["EXCLUDED_SOURCE_FILE_NAMES[variant=normal]": "outer.c test_anchor.swift", "GENERATE_TEST_ANCHOR": "YES", "INVOKE_SSAF": "NO"]),
            ], buildPhases: [TestSourcesBuildPhase([TestBuildFile(.file("outer.c"), buildConfigurationFilters: [.init(buildConfiguration: "Debug")])])], buildRules: [
                TestBuildRule(filePattern: "*.h", script: "true", outputs: ["$(DERIVED_FILES_DIR)/Generated.h"]),
            ]),
            TestStandardTarget("Headers", type: .objectLibrary, buildPhases: [TestSourcesBuildPhase(["only.h"])], buildRules: [
                TestBuildRule(filePattern: "*.other", script: "true", outputs: ["$(DERIVED_FILES_DIR)/source.c"]),
                TestBuildRule(filePattern: "*.h", script: "true", outputs: ["$(DERIVED_FILES_DIR)/$(CURRENT_VARIANT)/$(INPUT_FILE_NAME)"], outputFileLists: ["$(PROJECT_DIR)/Headers.xcfilelist"]),
            ]),
            TestStandardTarget("Inner", type: .objectLibrary, buildConfigurations: [
                TestBuildConfiguration("Debug", buildSettings: [
                    "EXCLUDED_SOURCE_FILE_NAMES[variant=normal]": "inner.swift",
                    "INVOKE_SSAF[variant=normal]": "NO",
                ]),
            ], buildPhases: [TestSourcesBuildPhase(["inner.swift", "inner.c"])]),
        ])
        let support = TestPackageProject("Dependencies", groupTree: TestGroup("Sources", children: []), buildConfigurations: [configuration], targets: [
            TestPackageProductTarget("Support", frameworksBuildPhase: TestFrameworksBuildPhase([
                TestBuildFile(.target("Vendor"), buildConfigurationFilters: [.init(buildConfiguration: "Debug")]),
            ])),
            TestPackageProductTarget("Vendor", frameworksBuildPhase: TestFrameworksBuildPhase([
                TestBuildFile(.namedReference(name: "Vendor.objlib", fileTypeIdentifier: "compiled.object-library"), buildConfigurationFilters: [.init(buildConfiguration: "Debug")]),
                TestBuildFile(.namedReference(name: "Linux.objlib", fileTypeIdentifier: "compiled.object-library"), platformFilters: [.init(platform: "linux")]),
            ])),
        ])
        let tester = try await TaskConstructionTester(getCore(), TestWorkspace("Test", projects: [project, package, support]))
        let parameters = BuildParameters(configuration: "Development")
        let targets = try ["Tool", "Selective", "Merged", "NoSourcesPhase"].map { name in
            BuildRequest.BuildTargetInfo(parameters: parameters, target: try #require(tester.workspace.target(named: name)))
        }
        let request = BuildRequest(parameters: parameters, buildTargets: targets, dependencyScope: dependencyScope, continueBuildingAfterErrors: false, useParallelTargets: true, useImplicitDependencies: true, useDryRun: false)
        let fs = PseudoFS()
        try fs.createDirectory(Path("/tmp/Test/Dependencies/Vendor.objlib"), recursive: true)
        try fs.write(Path("/tmp/Test/input.o"), contents: "")
        try fs.createDirectory(Path("/tmp/Test/Package/Copied.objlib"), recursive: true)
        try fs.write(Path("/tmp/Test/Package/Headers.xcfilelist"), contents: "$(DERIVED_FILES_DIR)/$(CURRENT_VARIANT)/Generated.h")
        try fs.write(Path("/tmp/Test/Package/Outputs.xcfilelist"), contents: "$(TARGET_BUILD_DIR)/Scripted.objlib/args.resp\n$(TARGET_BUILD_DIR)/Scripted.objlib/input.o")
        let arch = RunDestinationInfo.macOS.targetArchitecture
        let triple = "\(arch)-apple-macos"
        if dependencyScope == .workspace {
            let slice = Path("/tmp/Test/Package/Copied.objlib").join(arch)
            try fs.createDirectory(slice, recursive: true)
            try fs.write(slice.join("args.resp"), contents: "input.o")
        }
        if dependencyScope == .buildRequest {
            let slice = Path("/tmp/Test/Package/Prebuilt.objlib").join(triple)
            try fs.createDirectory(slice, recursive: true)
            try fs.write(slice.join("args.resp"), contents: "input.o")
            let products = Path("/tmp/Test/Package/build/Development")
            for name in ["Outer.objlib", "Inner.objlib", "Inner_debug.objlib", "Filtered_debug.objlib", "Prelinked.objlib", "Prelinked_debug.objlib", "Named.objlib", "Named_debug.objlib", "Generated.objlib", "Scripted.objlib", "Copied.objlib", "Custom_debug.objlib"] {
                try fs.createDirectory(products.join(name), recursive: true)
            }
            for name in ["Scripted.objlib", "Custom_debug.objlib", "Copied.objlib"] {
                try fs.write(products.join(name + "/args.resp"), contents: "input.o")
            }
            try fs.createDirectory(products.join("Headers.objlib"), recursive: true)
            try fs.createDirectory(products.join("Filtered.objlib"), recursive: true)
            for name in ["Outer.objlib", "Inner_debug.objlib"] {
                try fs.write(products.join(name + ".ssaf-staticlib.json"), contents: "{}")
            }
        }
        await tester.checkBuild(runDestination: .macOS, buildRequest: request, fs: fs) { results in
            results.checkWarning(.contains("static-library dependency 'Outer' does not build that variant"))
            results.checkNoDiagnostics()
            results.checkNoTask(.matchTargetName("NoSourcesPhase"), .matchRuleType("RegisterExecutionPolicyException"))
            results.checkTaskExists(.matchTargetName("Merged"), .matchRuleType("Ld"), .matchRuleItem("debug"))
            results.checkTaskExists(.matchTargetName("Merged"), .matchRuleType("RegisterExecutionPolicyException"), .matchRuleItemBasename("Merged_debug.dylib"))
            results.checkNoTask(.matchTargetName("Selective"), .matchRuleType("SymLink"), .matchRuleItemBasename("Selective"))
            results.checkTaskExists(.matchTargetName("Selective"), .matchRuleType("SymLink"), .matchRuleItemBasename("Selective_debug"))
            results.checkNoTask(.matchTargetName("Selective"), .matchRuleType("Ld"), .matchRuleItem("normal"))
            results.checkTaskExists(.matchTargetName("Selective"), .matchRuleType("Ld"), .matchRuleItem("debug"))
            results.checkNoTask(.matchTargetName("Selective"), .matchRuleType("RegisterExecutionPolicyException"), .matchRuleItemBasename("Selective"))
            for variant in ["normal", "debug"] {
                let suffix = variant == "normal" ? "" : "_debug"
                results.checkTask(.matchTargetName("Tool"), .matchRuleType("Ld"), .matchRuleItem(variant)) { task in
                    let arguments = Array(task.commandLineAsStrings)
                    var expected = ["Outer.objlib", "Inner\(suffix).objlib"]
                    if dependencyScope == .workspace { expected.append("Prebuilt.objlib") }
                    if variant == "debug" {
                        expected.append("Filtered_debug.objlib")
                    }
                    expected += ["Prelinked\(suffix).objlib", "Named\(suffix).objlib"]
                    if variant == "normal" {
                        expected += ["Generated.objlib", "Scripted.objlib"]
                        if dependencyScope == .buildRequest { expected.append("Copied.objlib") }
                        expected.append("Vendor.objlib")
                        let copySlice = dependencyScope == .workspace ? "/\(arch)" : ""
                        #expect(arguments.contains { $0.hasSuffix("/Copied.objlib\(copySlice)/args.resp") })
                    } else {
                        expected.append("Custom_debug.objlib")
                    }
                    #expect(!arguments.contains { $0.hasSuffix("/Filtered.swiftmodule") })
                    #expect(!arguments.contains { $0.hasSuffix("/Prelinked.swiftmodule") })
                    let libraries = arguments.filter { $0.hasSuffix(".objlib/args.resp") }.map { Path($0).dirname.basename }
                    #expect(libraries == expected)
                    if variant == "normal" {
                        #expect(task.inputs.contains { $0.path.str.hasSuffix("/Scripted.objlib/args.resp") })
                        if dependencyScope == .buildRequest {
                            #expect(task.inputs.contains { $0.path.basename == "Scripted.objlib" })
                        } else {
                            #expect(task.inputs.contains { $0.path.str.hasSuffix("/Scripted.objlib/input.o") })
                        }
                    }
                    let slice = dependencyScope == .buildRequest ? "/\(triple)" : ""
                    let response = "/tmp/Test/Package/Prebuilt.objlib\(slice)/args.resp"
                    #expect(arguments.contains("@" + response))
                    if dependencyScope == .buildRequest {
                        #expect(task.inputs.contains { $0.path.str == response })
                    }
                    #expect(arguments.contains("@/tmp/Test/Dependencies/Vendor.objlib/args.resp") == (variant == "normal"))
                    task.checkCommandLineMatches([.anySequence, .suffix("/Inner\(suffix).objlib/args.resp"), .anySequence, "-lSupport", .anySequence])
                    let modules = arguments.filter { $0.hasSuffix("/Inner.swiftmodule") }
                    if variant == "debug" {
                        #expect(modules.contains { $0.contains("/Objects-debug/") })
                    } else {
                        #expect(modules.isEmpty)
                    }
                }
            }
            let summaries = results.getTasks(.matchTargetName("Tool"), .matchRuleType("LinkEntity"))
            #expect(!summaries.contains { $0.inputs.contains { $0.path.basename == "Scripted.objlib.ssaf-staticlib.json" } })
            #expect(!summaries.contains { $0.inputs.contains { $0.path.basename == "Inner.objlib.ssaf-staticlib.json" } })
            #expect(summaries.contains { $0.inputs.contains { $0.path.basename == "Inner_debug.objlib.ssaf-staticlib.json" } })
        }
    }

    @Test(.requireSDKs(.windows))
    func objectLibraryAsOnlyStaticInput() async throws {
        let testWorkspace = TestWorkspace(
            "Test",
            projects: [
                TestPackageProject(
                    "aProject",
                    groupTree: TestGroup(
                        "Sources",
                        children: [
                            TestFile("a.swift")
                        ]),
                    buildConfigurations: [
                        TestBuildConfiguration(
                            "Debug",
                            buildSettings: [
                                "CODE_SIGNING_ALLOWED": "NO",
                                "PRODUCT_NAME": "$(TARGET_NAME)",
                                "SWIFT_VERSION": try await swiftVersion,
                                "SWIFT_EXEC": try await swiftCompilerPath.str,
                            ])
                    ],
                    targets: [
                        TestStandardTarget(
                            "StaticLib",
                            type: .staticLibrary,
                            buildPhases: [
                                // NO sources - only links the object library
                                // This is the key: no source files means no linkerInputNodes,
                                // so line 974's filter determines whether linking happens
                                TestFrameworksBuildPhase([
                                    "Library.objlib"
                                ]),
                                TestSourcesBuildPhase([]),
                            ],
                            dependencies: [
                                "Library"
                            ]
                        ),
                        TestStandardTarget(
                            "Library",
                            type: .objectLibrary,
                            buildPhases: [
                                TestSourcesBuildPhase([
                                    "a.swift"
                                ])
                            ]
                        ),
                    ])
            ])

        let core = try await getCore()
        let tester = try TaskConstructionTester(core, testWorkspace)

        await tester.checkBuild(BuildParameters(configuration: "Debug", overrides: [:]), runDestination: .host) { results in
            results.checkNoDiagnostics()
            // This test verifies that .objectLibrary is included in the
            // staticallyLinkedItemsInFrameworkPhase filter on line 974.
            //
            // Because StaticLib has NO source files:
            // - perArchTasks.isEmpty = true
            // - linkerInputNodes.isEmpty = true
            //
            // Line 999 checks: if (perArchTasks.isEmpty && staticallyLinkedItemsInFrameworkPhase.isEmpty)
            // Line 1005 checks: if (!linkerInputNodes.isEmpty || !staticallyLinkedItemsInFrameworkPhase.isEmpty)
            //
            // If .objectLibrary is NOT in the filter, staticallyLinkedItemsInFrameworkPhase would be empty,
            // causing line 999 to skip linking OR line 1005 to not create the linker task.

            // First check that a Libtool task exists - if .objectLibrary is missing from the filter,
            // no linker task would be created at all for a static lib with no sources
            results.checkTask(.matchRuleType("Libtool")) { task in
                // Verify the object library is being linked
                task.checkCommandLineMatches([.suffix("StaticLib.lib")])
            }
            // Also verify the object library file is in the build
            results.checkTask(.matchRuleType("AssembleObjectLibrary")) { task in
                task.checkCommandLineMatches([.suffix("Library.objlib")])
            }
        }
    }
}
