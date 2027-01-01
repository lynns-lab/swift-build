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
import Testing

import SWBCore
import SWBTestSupport
import SwiftBuildTestSupport
@_spi(Testing) import SWBUtil
import SWBProtocol
import SWBTaskExecution

@Suite
fileprivate struct ObjectLibraryBuildOperationTests: CoreBasedTests {
    @Test(.requireSDKs(.macOS))
    func nestedPackageParameters() async throws {
        let settings = ["PRODUCT_NAME": "$(TARGET_NAME)", "CODE_SIGNING_ALLOWED": "NO", "GENERATE_INFOPLIST_FILE": "YES"]
        let app = TestProject("App", groupTree: TestGroup("Sources", children: [TestFile("main.c")]), buildConfigurations: [
            TestBuildConfiguration("Release", buildSettings: settings),
        ], targets: [
            TestStandardTarget("App", type: .application, buildPhases: [
                TestSourcesBuildPhase(["main.c"]),
                TestFrameworksBuildPhase([TestBuildFile(.target("Parent"))]),
            ], dependencies: ["Parent"]),
        ])
        let package = TestPackageProject("Package", groupTree: TestGroup("Sources", children: [TestFile("Vendor.framework")]), buildConfigurations: [
            TestBuildConfiguration("Debug", buildSettings: settings),
            TestBuildConfiguration("Release", buildSettings: settings),
        ], targets: [
            TestPackageProductTarget("Parent", frameworksBuildPhase: TestFrameworksBuildPhase([TestBuildFile(.target("Nested"))]), dependencies: ["Nested"]),
            TestPackageProductTarget("Nested", frameworksBuildPhase: TestFrameworksBuildPhase([
                TestBuildFile(.namedReference(name: "Vendor.objlib", fileTypeIdentifier: "compiled.object-library"), buildConfigurationFilters: [.init(buildConfiguration: "Debug")]),
                TestBuildFile(.file("Vendor.framework"), buildConfigurationFilters: [.init(buildConfiguration: "Debug")]),
            ])),
        ])
        let tester = try await BuildOperationTester(getCore(), TestWorkspace("Test", projects: [app, package]), simulated: true)
        let release = BuildParameters(configuration: "Release")
        let targets = tester.workspace.projects.flatMap { $0.targets }.map { target in
            BuildRequest.BuildTargetInfo(parameters: target.name == "Nested" ? BuildParameters(configuration: "Debug") : release, target: target)
        }
        let request = BuildRequest(parameters: release, buildTargets: targets, continueBuildingAfterErrors: false, useParallelTargets: true, useImplicitDependencies: false, useDryRun: false)
        try await tester.checkBuildDescription(release, runDestination: .macOS, buildRequest: request) { results in
            results.checkTask(.matchTargetName("App"), .matchRuleType("Ld")) { task in
                task.checkCommandLineMatches([.anySequence, .suffix("/Vendor.objlib/args.resp"), .anySequence])
                task.checkCommandLineContains(["-framework", "Vendor"])
            }
            results.checkTaskExists(.matchTargetName("App"), .matchRuleType("Copy"), .matchRuleItemPattern(.suffix("/Package/Vendor.framework")))
            results.checkNoDiagnostics()
        }
    }

    @Test(.requireSDKs(.host))
    func objectLibraryBasics() async throws {
        try await withTemporaryDirectory { tmpDirPath async throws -> Void in
            let testWorkspace = TestWorkspace(
                "Test",
                sourceRoot: tmpDirPath.join("Test"),
                projects: [
                    TestProject(
                        "aProject",
                        groupTree: TestGroup(
                            "Sources",
                            children: [
                                TestFile("a.c"),
                                TestFile("b.c"),
                            ]),
                        buildConfigurations: [
                            TestBuildConfiguration(
                                "Debug",
                                buildSettings: [
                                    "CODE_SIGNING_ALLOWED": "NO",
                                    "PRODUCT_NAME": "$(TARGET_NAME)",
                                ]),
                        ],
                        targets: [
                            TestStandardTarget(
                                "Library",
                                type: .objectLibrary,
                                buildPhases: [
                                    TestSourcesBuildPhase([
                                        "a.c",
                                        "b.c",
                                    ]),
                                ]
                            ),
                        ])
                ])
            let tester = try await BuildOperationTester(getCore(), testWorkspace, simulated: false)

            try await tester.fs.writeFileContents(tmpDirPath.join("Test/aProject/a.c")) {
                $0 <<< "void foo(void) {}\n"
            }

            try await tester.fs.writeFileContents(tmpDirPath.join("Test/aProject/b.c")) {
                $0 <<< "void bar(void) {}\n"
            }

            try await tester.checkBuild(runDestination: .host) { results in
                results.checkNoDiagnostics()
                let libPath = try await tmpDirPath.join("Test/aProject/build/Debug\(RunDestinationInfo.host.builtProductsDirSuffix(core: getCore()))/Library.objlib")
                #expect(tester.fs.exists(libPath))
                try #expect(tester.fs.listdir(libPath).sorted() == ["a.o", "args.resp", "b.o"])
            }
        }
    }

    @Test(.requireSDKs(.host))
    func consumingObjectLibrary_ld() async throws {
        try await withTemporaryDirectory { tmpDirPath async throws -> Void in
            let testWorkspace = TestWorkspace(
                "Test",
                sourceRoot: tmpDirPath.join("Test"),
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
                                ]),
                        ],
                        targets: [
                            TestStandardTarget(
                                "Tool",
                                type: .commandLineTool,
                                buildPhases: [
                                    TestSourcesBuildPhase([
                                        "b.swift",
                                    ]),
                                    TestFrameworksBuildPhase([
                                        "Library.objlib"
                                    ])
                                ],
                                dependencies: [
                                    "Library",
                                ]
                            ),
                            TestStandardTarget(
                                "Library",
                                type: .objectLibrary,
                                buildPhases: [
                                    TestSourcesBuildPhase([
                                        "a.swift",
                                    ]),
                                ]
                            ),
                        ])
                ])
            let tester = try await BuildOperationTester(getCore(), testWorkspace, simulated: false)

            try await tester.fs.writeFileContents(tmpDirPath.join("Test/aProject/a.swift")) {
                $0 <<< """
                    public struct Foo {
                        public var x: Int

                        public init(x: Int) {
                            self.x = x
                        }
                    }
                """
            }

            try await tester.fs.writeFileContents(tmpDirPath.join("Test/aProject/b.swift")) {
                $0 <<< """
                    import Library

                    @main
                    struct Entry {
                        static func main() {
                            let f = Foo(x: 42)
                            print(f)
                        }
                    }

                """
            }

            try await tester.checkBuild(runDestination: .host) { results in
                results.checkNoDiagnostics()
                results.checkTaskExists(.matchRuleType("Ld"))
            }
        }
    }

    @Test(.requireSDKs(.macOS), arguments: [false, true])
    func nestedObjectLibraries(directReference: Bool) async throws {
        try await withTemporaryDirectory { tmpDirPath in
            let root = tmpDirPath.join("Object Libraries")
            let input = directReference ? "value.h" : "value.swift"
            let archs = directReference ? ["arm64", "x86_64"] : ["arm64"]
            let toolInputs = directReference ? ["Outer", "Inner"] : ["Outer"]
            let project = TestProject(
                "Project",
                groupTree: TestGroup("Sources", children: [
                    TestFile("main.c"), TestFile(input),
                    TestFile("Forwarder.objlib", fileType: "compiled.object-library", sourceTree: .buildSetting("BUILT_PRODUCTS_DIR")),
                ]),
                buildConfigurations: [TestBuildConfiguration("Debug", buildSettings: [
                    "PRODUCT_NAME": "$(TARGET_NAME)",
                    "CODE_SIGN_IDENTITY": "-",
                    "CODE_SIGN_ENTITLEMENTS": "Tool.entitlements",
                    "DEPLOYMENT_LOCATION": directReference ? "YES" : "NO",
                    "DSTROOT": root.join("dst").str,
                    "SWIFT_VERSION": try await swiftVersion,
                    "LINKER_DRIVER": "auto",
                    "ARCHS": archs.joined(separator: " "),
                    "MACOSX_DEPLOYMENT_TARGET": "15.0",
                    "BUILD_VARIANTS": "normal debug",
                    "ENABLE_VARIANT_AWARE_STATIC_LINKING": "YES",
                ])],
                targets: [
                    TestStandardTarget("Tool", type: .commandLineTool, buildPhases: [
                        TestSourcesBuildPhase([]),
                        TestFrameworksBuildPhase(toolInputs.map { TestBuildFile(.target($0)) }),
                    ], dependencies: toolInputs.map { TestTargetDependency($0) }),
                    TestStandardTarget("Outer", type: .objectLibrary, buildPhases: [
                        TestSourcesBuildPhase(["main.c"]),
                        TestFrameworksBuildPhase([TestBuildFile(.file("Forwarder.objlib"))]),
                    ], dependencies: ["Forwarder"]),
                    TestStandardTarget("Forwarder", type: .objectLibrary, buildPhases: [
                        TestSourcesBuildPhase([]),
                        TestFrameworksBuildPhase([TestBuildFile(.target("Inner"))]),
                    ], dependencies: ["Inner"], productReferenceName: "$(EXECUTABLE_NAME)"),
                    TestStandardTarget("Inner", type: .objectLibrary, buildPhases: [
                        TestSourcesBuildPhase([TestBuildFile(input)]),
                    ], buildRules: directReference ? [
                        TestBuildRule(filePattern: "*.h", script: #"cp "$INPUT_FILE_PATH" "$SCRIPT_OUTPUT_FILE_0""#, outputs: ["$(DERIVED_FILES_DIR)/$(CURRENT_VARIANT)/$(CURRENT_ARCH)/value.swift"]),
                    ] : []),
                ])
            let workspace = TestWorkspace("Test", sourceRoot: root, projects: [project])
            let tester = try await BuildOperationTester(getCore(), workspace, simulated: false)
            try await tester.fs.writeFileContents(root.join("Project/main.c")) {
                $0 <<< "int value(void); int main(void) { return value(); }\n"
            }
            try await tester.fs.writeFileContents(root.join("Project").join(input)) {
                $0 <<< "@_cdecl(\"value\") public func value() -> Int32 { 0 }\n"
            }

            let parameters = BuildParameters(configuration: "Debug", overrides: ["ONLY_ACTIVE_ARCH": "NO"])
            if directReference {
                let oldProduct = root.join("Project/build/UninstalledProducts/macosx/Inner_debug.objlib")
                try tester.fs.createDirectory(oldProduct.dirname, recursive: true)
                try tester.fs.symlink(oldProduct, target: root.join("removed"))
            }
            try await tester.fs.writePlist(root.join("Project/Tool.entitlements"), .plDict([:]))
            try await tester.checkBuild(parameters: parameters, runDestination: .macOS, persistent: true, signableTargets: ["Tool"]) { results in
                results.checkNoDiagnostics()
                for name in ["Tool", "Tool_debug"] {
                    results.checkTaskExists(.matchTargetName("Tool"), .matchRuleType("CodeSign"), .matchRuleItemBasename(name))
                }
                for arch in archs {
                    let response = directReference ? "/\(arch)/args.resp" : "/args.resp"
                    results.checkTask(.matchTargetName("Tool"), .matchRuleType("Ld"), .matchRuleItem("debug"), .matchRuleItemPattern(.suffix(directReference ? "/\(arch)/Binary/Tool_debug" : "/Tool_debug"))) { task in
                        task.checkCommandLineMatches([.suffix("swiftc"), .anySequence, .suffix("/Outer_debug.objlib" + response), .anySequence])
                        #expect(task.commandLineAsStrings.filter { $0.hasSuffix("/Inner_debug.objlib" + response) }.count == 1)
                    }
                }
                if directReference {
                    results.checkTaskExists(.matchTargetName("Tool"), .matchRuleType("CreateUniversalBinary"), .matchRuleItem("debug"))
                    let binary = try MachO(reader: BinaryReader(data: tester.fs.read(root.join("dst/usr/local/bin/Tool_debug"))))
                    #expect(try binary.slices().map(\.arch).sorted() == archs)
                    results.checkNoTask(.matchTargetName("Inner"), .matchRuleType("CreateUniversalBinary"))
                }
            }
            try await tester.checkNullBuild(parameters: parameters, runDestination: .macOS, persistent: true, signableTargets: ["Tool"])

            try await tester.fs.writeFileContents(root.join("Project").join(input)) {
                $0 <<< "@_cdecl(\"value\") public func value() -> Int32 { 42 }\n"
            }
            try await tester.checkBuild(parameters: parameters, runDestination: .macOS, persistent: true, signableTargets: ["Tool"]) { results in
                results.checkNoDiagnostics()
                results.checkTaskExists(.matchTargetName("Inner"), .matchRuleType("AssembleObjectLibrary"), .matchRuleItem("normal"))
                #expect(results.getTasks(.matchTargetName("Tool"), .matchRuleType("Ld"), .matchRuleItem("normal")).count == archs.count)
            }
            let thin = BuildParameters(configuration: "Debug", overrides: ["ARCHS": "arm64", "ONLY_ACTIVE_ARCH": "NO"])
            let tool = try #require(tester.workspace.allTargets.first { $0.name == "Tool" })
            let request = BuildRequest(parameters: thin, buildTargets: [.init(parameters: thin, target: tool)], dependencyScope: .buildRequest, continueBuildingAfterErrors: false, useParallelTargets: true, useImplicitDependencies: true, useDryRun: false)
            try await tester.checkBuildDescription(thin, runDestination: .macOS, buildRequest: request, signableTargets: ["Tool"]) { results in
                results.checkTask(.matchTargetName("Tool"), .matchRuleType("Ld"), .matchRuleItem("debug")) { task in
                    let response = directReference ? "/arm64/args.resp" : "/args.resp"
                    task.checkCommandLineMatches([.suffix("swiftc"), .anySequence, .suffix("/Outer_debug.objlib" + response), .anySequence, .suffix("/Inner_debug.objlib" + response), .anySequence])
                }
                results.checkNoDiagnostics()
            }
            if directReference {
                for build in [thin, parameters] {
                    try await tester.checkBuild(parameters: build, runDestination: .macOS, persistent: true, signableTargets: ["Tool"]) { results in
                        results.checkNoDiagnostics()
                    }
                }
                let product = root.join("Project/build/UninstalledProducts/macosx/Inner.objlib")
                #expect(try tester.fs.listdir(product).sorted() == archs)
            }
        }
    }

    @Test(.requireSDKs(.host))
    func consumingObjectLibrary_libtool() async throws {
        try await withTemporaryDirectory { tmpDirPath async throws -> Void in
            let testWorkspace = TestWorkspace(
                "Test",
                sourceRoot: tmpDirPath.join("Test"),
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
                                    "LIBTOOL_USE_RESPONSE_FILE": "NO",
                                ]),
                        ],
                        targets: [
                            TestStandardTarget(
                                "StaticLibrary",
                                type: .staticLibrary,
                                buildPhases: [
                                    TestSourcesBuildPhase([
                                        "b.swift",
                                    ]),
                                    TestFrameworksBuildPhase([
                                        "Library.objlib"
                                    ])
                                ],
                                dependencies: [
                                    "Library",
                                ]
                            ),
                            TestStandardTarget(
                                "Library",
                                type: .objectLibrary,
                                buildPhases: [
                                    TestSourcesBuildPhase([
                                        "a.swift",
                                    ]),
                                ]
                            ),
                        ])
                ])
            let tester = try await BuildOperationTester(getCore(), testWorkspace, simulated: false)

            try await tester.fs.writeFileContents(tmpDirPath.join("Test/aProject/a.swift")) {
                $0 <<< """
                    public struct Foo {
                        public var x: Int

                        public init(x: Int) {
                            self.x = x
                        }
                    }
                """
            }

            try await tester.fs.writeFileContents(tmpDirPath.join("Test/aProject/b.swift")) {
                $0 <<< """
                    import Library

                    @main
                    struct Entry {
                        static func main() {
                            let f = Foo(x: 42)
                            print(f)
                        }
                    }

                """
            }

            try await tester.checkBuild(runDestination: .host) { results in
                results.checkNoDiagnostics()
                results.checkTaskExists(.matchRuleType("Libtool"))
            }
        }
    }

    @Test(.requireSDKs(.host), .skipHostOS(.windows, "https://github.com/swiftlang/swift-foundation/issues/1507"))
    func consumingObjectLibraryIncrementalBuild() async throws {
        try await withTemporaryDirectory { tmpDirPath async throws -> Void in
            let testWorkspace = TestWorkspace(
                "Test",
                sourceRoot: tmpDirPath.join("Test"),
                projects: [
                    TestProject(
                        "aProject",
                        groupTree: TestGroup(
                            "Sources",
                            children: [
                                TestFile("a.swift"),
                                TestFile("b.swift"),
                                TestFile("c.swift"),
                            ]),
                        buildConfigurations: [
                            TestBuildConfiguration(
                                "Debug",
                                buildSettings: [
                                    "CODE_SIGNING_ALLOWED": "NO",
                                    "PRODUCT_NAME": "$(TARGET_NAME)",
                                    "SWIFT_VERSION": try await swiftVersion,
                                ]),
                        ],
                        targets: [
                            TestStandardTarget(
                                "Tool",
                                type: .commandLineTool,
                                buildPhases: [
                                    TestSourcesBuildPhase([
                                        "b.swift",
                                    ]),
                                    TestFrameworksBuildPhase([
                                        "Library.objlib"
                                    ])
                                ],
                                dependencies: [
                                    "Library",
                                    "StaticLibrary",
                                ]
                            ),
                            TestStandardTarget(
                                "StaticLibrary",
                                type: .staticLibrary,
                                buildPhases: [
                                    TestSourcesBuildPhase([
                                        "c.swift",
                                    ]),
                                    TestFrameworksBuildPhase([
                                        "Library.objlib"
                                    ])
                                ],
                                dependencies: [
                                    "Library",
                                ]
                            ),
                            TestStandardTarget(
                                "Library",
                                type: .objectLibrary,
                                buildPhases: [
                                    TestSourcesBuildPhase([
                                        "a.swift",
                                    ]),
                                ]
                            ),
                        ])
                ])
            let tester = try await BuildOperationTester(getCore(), testWorkspace, simulated: false)

            try await tester.fs.writeFileContents(tmpDirPath.join("Test/aProject/a.swift")) {
                $0 <<< """
                    public struct Foo {
                        public var x: Int

                        public init(x: Int) {
                            self.x = x
                        }
                    }
                """
            }

            try await tester.fs.writeFileContents(tmpDirPath.join("Test/aProject/b.swift")) {
                $0 <<< """
                    import Library

                    @main
                    struct Entry {
                        static func main() {
                            let f = Foo(x: 42)
                            print(f)
                        }
                    }

                """
            }

            try await tester.fs.writeFileContents(tmpDirPath.join("Test/aProject/c.swift")) {
                $0 <<< """
                    import Library
                    func foo() {
                        let f = Foo(x: 42)
                        print(f)
                    }
                """
            }

            try await tester.checkBuild(runDestination: .host, persistent: true) { results in
                results.checkNoDiagnostics()
            }

            try await tester.checkNullBuild(runDestination: .host, persistent: true)

            try await tester.fs.writeFileContents(tmpDirPath.join("Test/aProject/a.swift")) {
                $0 <<< """
                    public struct Foo {
                        public var x: Int

                        public init(x: Int) {
                            print("hello, world!")
                            self.x = x
                        }
                    }
                """
            }

            try await tester.checkBuild(runDestination: .host, persistent: true) { results in
                results.checkNoDiagnostics()
                // We should both reassemble the object library and relink the executable/static library after updating an object file.
                results.checkTaskExists(.matchRuleType("AssembleObjectLibrary"))
                results.checkTaskExists(.matchRuleType("Ld"))
                results.checkTaskExists(.matchRuleType("Libtool"))
            }

            try await tester.checkNullBuild(runDestination: .host, persistent: true)
        }
    }

    // Regression test for https://github.com/swiftlang/swift-build/issues/1353
    @Test(.requireSDKs(.host))
    func dynamicLibraryConsumingObjectLibraryWithCodeCoverage() async throws {
        try await withTemporaryDirectory { tmpDirPath async throws -> Void in
            let testWorkspace = TestWorkspace(
                "Test",
                sourceRoot: tmpDirPath.join("Test"),
                projects: [
                    TestPackageProject(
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
                                    "LINKER_DRIVER": "auto",
                                ]),
                        ],
                        targets: [
                            TestStandardTarget(
                                "Dylib",
                                type: .dynamicLibrary,
                                buildConfigurations: [
                                    TestBuildConfiguration("Debug", buildSettings: [
                                        "EXECUTABLE_PREFIX": "lib",
                                        "EXECUTABLE_PREFIX[sdk=windows*]": "",
                                    ])
                                ],
                                buildPhases: [
                                    TestSourcesBuildPhase([]),
                                    TestFrameworksBuildPhase([
                                        "Library.objlib"
                                    ])
                                ],
                                dependencies: [
                                    "Library",
                                ]
                            ),
                            TestStandardTarget(
                                "Library",
                                type: .objectLibrary,
                                buildPhases: [
                                    TestSourcesBuildPhase([
                                        "a.swift",
                                        "b.swift",
                                    ]),
                                ]
                            ),
                        ])
                ])
            let tester = try await BuildOperationTester(getCore(), testWorkspace, simulated: false)

            try await tester.fs.writeFileContents(tmpDirPath.join("Test/aProject/a.swift")) {
                $0 <<< "public func foo() {}"
            }

            try await tester.fs.writeFileContents(tmpDirPath.join("Test/aProject/b.swift")) {
                $0 <<< "public func bar() {}"
            }

            try await tester.checkBuild(runDestination: .host) { results in
                results.checkNoDiagnostics()
            }

            let coverageParameters = BuildParameters(configuration: "Debug", overrides: ["CLANG_COVERAGE_MAPPING": "YES"])
            let isFreeBSD = try ProcessInfo.processInfo.hostOperatingSystem() == .freebsd
            try await tester.checkBuild(parameters: coverageParameters, runDestination: .host) { results in
                if isFreeBSD {
                    // Toolchains whose swift-driver predates
                    // https://github.com/swiftlang/swift-driver/commit/320cf9c71292bb9ffb1b208ad5bb7f390270bce6
                    // pass -u__llvm_profile_runtime to clang when linking for FreeBSD, which clang ignores with a warning.
                    results.checkWarning(.contains("Argument unused during compilation: '-u __llvm_profile_runtime'"), failIfNotFound: false)
                }
                results.checkNoDiagnostics()
                results.checkTask(.matchRuleType("Ld")) { task in
                    task.checkCommandLineContains(["-profile-generate"])
                }
            }
        }
    }
}
