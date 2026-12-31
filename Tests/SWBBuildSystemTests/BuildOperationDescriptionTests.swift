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

import SWBUtil
import SWBCore
import struct SWBProtocol.ArenaInfo
import SWBTestSupport
import SwiftBuildTestSupport
import SWBTaskConstruction
import SWBTaskExecution

/// Tests for how the build operation interacts with the build description objects.
@Suite
fileprivate struct BuildOperationDescriptionTests: CoreBasedTests {
    private func compareTasks(_ oldTask: Task, _ newTask: Task, tasksShouldBeTheSameObject: Bool, sourceLocation: SourceLocation = #_sourceLocation) throws {
        if tasksShouldBeTheSameObject {
            #expect(oldTask === newTask, "restored-from-cache task is not the same as the constructed task, but should be: \(newTask)", sourceLocation: sourceLocation)
            return
        } else {
            guard oldTask !== newTask else {
                Issue.record("restored-from-cache task is the same as the constructed task, but should be a different instance: \(newTask)", sourceLocation: sourceLocation)
                return
            }
        }

        // Compare the old and new tasks.
        #expect(oldTask.ruleInfo == newTask.ruleInfo)
        let ruleInfo = oldTask.ruleInfo.joined(separator: " ")
        #expect(oldTask.commandLine == newTask.commandLine)
        #expect(oldTask.environment == newTask.environment)
        if oldTask.action == nil {
            #expect(newTask.action == nil, "task actions differ for restored Task '\(ruleInfo)': should be nil, but is \(type(of: oldTask.action))", sourceLocation: sourceLocation)
        } else {
            #expect(type(of: oldTask.action) == type(of: newTask.action), "task actions differ for Task '\(ruleInfo)': should be \(type(of: oldTask.action)), but is \(type(of: oldTask.action))", sourceLocation: sourceLocation)
        }
        #expect(oldTask.forTarget == newTask.forTarget)
        #expect(oldTask.execDescription == newTask.execDescription)
        if oldTask.type === GateTask.type || newTask.type === GateTask.type {
            #expect(oldTask.type === GateTask.type && newTask.type === GateTask.type)
        } else {
            let oldTaskType = try #require(oldTask.type as? CommandLineToolSpec)
            let newTaskType = try #require(newTask.type as? CommandLineToolSpec)
            #expect(oldTaskType == newTaskType, "taskTypes differ for restored Task '\(ruleInfo)': \(String(describing: oldTask.type)) is not equal to \(String(describing: newTask.type))", sourceLocation: sourceLocation)
        }
    }

    private func compareRunTasks(_ oldTask: Task, _ newTask: Task, tasksShouldBeTheSameObject: Bool, _ newResults: BuildOperationTester.BuildResults, sourceLocation: SourceLocation = #_sourceLocation) throws {
        // Compare the old and new tasks.
        try compareTasks(oldTask, newTask, tasksShouldBeTheSameObject: tasksShouldBeTheSameObject, sourceLocation: sourceLocation)

        // Make sure the new tasks ran.
        newResults.check(event: .taskHadEvent(newTask, event: .started), precedes: .taskHadEvent(newTask, event: .completed))
    }

    private func getTestWorkspace(in tmpDir: Path) async throws -> TestWorkspace {
        let swiftVersion = try await self.swiftVersion
        return TestWorkspace(
            "Test",
            sourceRoot: tmpDir.join("Test"),
            projects: [
                TestProject(
                    "aProject",
                    groupTree: TestGroup(
                        "Sources", children: [
                            // Application sources
                            TestFile("main.c"),
                            TestFile("Info-Foo.plist"),

                            // Framework sources
                            TestFile("Bar.h"),
                            TestFile("Bar.m"),
                            TestFile("Baz.h"),
                            TestFile("Baz.m"),
                            TestFile("Quux.swift"),
                            TestFile("Crux.swift"),
                            TestFile("Info-Bar.plist"),
                        ]),
                    buildConfigurations: [TestBuildConfiguration(
                        "Debug",
                        buildSettings: [
                            "PRODUCT_NAME": "$(TARGET_NAME)",
                            "VERSIONING_SYSTEM": "apple-generic",
                            "CURRENT_PROJECT_VERSION": "3.1",
                            "ENABLE_SDK_IMPORTS": "NO",
                        ]
                    )],
                    targets: [
                        TestStandardTarget(
                            "Foo", type: .application,
                            buildConfigurations: [
                                TestBuildConfiguration(
                                    "Debug",
                                    buildSettings: [
                                        "INFOPLIST_FILE": "Info-Foo.plist",
                                        "SWIFT_VERSION": swiftVersion,
                                    ]
                                ),
                            ],
                            buildPhases: [
                                TestHeadersBuildPhase([]),
                                TestSourcesBuildPhase(["main.c"]),
                                TestFrameworksBuildPhase(["Bar.framework"]),
                                TestCopyFilesBuildPhase(["Bar.framework"], destinationSubfolder: .frameworks, onlyForDeployment: false),
                            ],
                            dependencies: ["Bar"]
                        ),
                        TestStandardTarget(
                            "Bar", type: .framework,
                            buildConfigurations: [
                                TestBuildConfiguration(
                                    "Debug",
                                    buildSettings: [
                                        "INFOPLIST_FILE": "Info-Bar.plist",
                                        "DEFINES_MODULE": "YES",
                                        "ALWAYS_SEARCH_USER_PATHS": "NO",
                                        "CLANG_ENABLE_MODULES": "YES",
                                        "SWIFT_VERSION": swiftVersion,
                                    ]
                                ),
                            ],
                            buildPhases: [
                                TestHeadersBuildPhase([
                                    TestBuildFile("Bar.h", headerVisibility: .public),
                                    TestBuildFile("Baz.h", headerVisibility: .public),
                                ]),
                                TestSourcesBuildPhase(["Bar.m", "Baz.m", "Quux.swift", "Crux.swift"]),
                                TestFrameworksBuildPhase([]),
                            ]),
                    ])
            ])
    }

    /// Generate a `BuildDescription` from our test workspace, build it, and check results.  Then try doing it again to make sure we can use the results loaded from the on-disk cache.
    @Test(.requireSDKs(.macOS), .requireXcode16())
    func onDiskBuildDescriptionCache() async throws {
        try await withTemporaryDirectory { tmpDirPath in
            let testWorkspace = try await getTestWorkspace(in: tmpDirPath)

            // Don't use an in-memory cache since we are testing deserializing build descriptions from disk.
            let tester = try await BuildOperationTester(getCore(), testWorkspace, simulated: false, buildDescriptionMaxCacheSize: (inMemory: 0, onDisk: 2))

            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/main.c")) { stream in
                stream <<< "int main() { return 0; }\n"
            }
            try await tester.fs.writePlist(testWorkspace.sourceRoot.join("aProject/Info-Foo.plist"), .plDict(["key": .plString("value")]))
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Bar.h"))  { $0 <<< "#include \"Baz.h\"\n" }
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Bar.m")) { _ in }
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Baz.h"))  { _ in }
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Baz.m")) { _ in }
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Quux.swift")) { _ in }
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Crux.swift")) { _ in }
            try await tester.fs.writePlist(testWorkspace.sourceRoot.join("aProject/Info-Bar.plist"), .plDict(["key": .plString("value")]))

            // Create a new build description, build from it, and check results.
            let firstDesc = try await tester.checkBuild(runDestination: .macOS) { results in
                let firstDesc = results.buildDescription

                // Check that we got the BuildDescription in the expected way.
                #expect(results.buildDescriptionInfo.source == .new)
                #expect(results.buildDescriptionInfo.inMemoryCacheSize == 0)
                #expect(results.buildDescriptionInfo.onDiskCacheSize(fs: tester.fs) == 1)

                // Make sure the description's files exist on disk.
                #expect(tester.fs.exists(firstDesc.packagePath))
                #expect(tester.fs.exists(firstDesc.manifestPath))
                #expect(tester.fs.exists(firstDesc.serializedBuildDescriptionPath))

                // Check that there were no errors or warnings.
                results.checkNoDiagnostics()

                // Check that the delegate was passed build started and build ended events in the right place.
                results.checkCapstoneEvents()

                // FIXME: We should be running swift-stdlib-tool for the app here, since the framework contains Swift, but presently it breaks due to <rdar://problem/28343103> [Swift Build] Build failure when building a Swift app (swift-stdlib-tool issue?)

                // Do some checking of the results to make sure we got the commands we expect.
                #expect(results.checkTasks(.matchRuleType("MkDir")) { $0 }.count == 9)
                #expect(results.checkTasks(.matchRuleType("WriteAuxiliaryFile")) { $0 }.count == 31)
                #expect(results.checkTasks(.matchRuleType("SymLink")) { $0 }.count == 6)
                #expect(results.checkTasks(.matchRuleType("ProcessInfoPlistFile")) { $0 }.count == 2)
                #expect(results.checkTasks(.matchRuleType("CompileC")) { $0 }.count == 5)
                #expect(results.checkTasks(.matchRuleType("SwiftDriver")) { $0 }.count == 1)
                #expect(results.checkTasks(.matchRuleType("SwiftDriver Compilation Requirements")) { $0 }.count == 1)
                #expect(results.checkTasks(.matchRuleType("SwiftDriver Compilation")) { $0 }.count == 1)
                #expect(results.checkTasks(.matchRuleType("SwiftCompile")) { $0 }.count == 2)
                #expect(results.checkTasks(.matchRuleType("SwiftEmitModule")) { $0 }.count == 1)
                #expect(results.checkTasks(.matchRuleType("SwiftMergeGeneratedHeaders")) { $0 }.count == 1)
                #expect(results.checkTasks(.matchRuleType("Ld")) { $0 }.count == 2)
                #expect(results.checkTasks(.matchRuleType("CpHeader")) { $0 }.count == 2)
                #expect(results.checkTasks(.matchRuleType("Copy")) { $0 }.count == 6)
                #expect(results.checkTasks(.matchRuleType("Touch")) { $0 }.count == 2)
                #expect(results.checkTasks(.matchRuleType("RegisterWithLaunchServices")) { $0 }.count == 1)

                return firstDesc
            }

            // Build again with different overrides, to make sure we build a new set of tasks.
            let secondParameters = BuildParameters(configuration: "Debug", commandLineOverrides: ["OTHER_CFLAGS": "$(inherited) -DFOO"])
            let secondBuildRequest = BuildRequest(parameters: secondParameters, buildTargets: tester.workspace.projects[0].targets.map({ BuildRequest.BuildTargetInfo(parameters: secondParameters, target: $0) }), dependencyScope: .workspace, continueBuildingAfterErrors: true, useParallelTargets: true, useImplicitDependencies: false, useDryRun: false)
            let secondDesc = try await tester.checkBuild(parameters: secondParameters, runDestination: .macOS, buildRequest: secondBuildRequest) { results in
                let secondDesc = results.buildDescription

                // Check that we got the BuildDescription in the expected way.
                #expect(results.buildDescriptionInfo.source == .new)
                #expect(results.buildDescriptionInfo.inMemoryCacheSize == 0)
                #expect(results.buildDescriptionInfo.onDiskCacheSize(fs: tester.fs) == 2)

                // Make sure the files for both descriptions exist on disk.
                #expect(tester.fs.exists(firstDesc.packagePath))
                #expect(tester.fs.exists(firstDesc.manifestPath))
                #expect(tester.fs.exists(firstDesc.serializedBuildDescriptionPath))
                #expect(tester.fs.exists(secondDesc.packagePath))
                #expect(tester.fs.exists(secondDesc.manifestPath))
                #expect(tester.fs.exists(secondDesc.serializedBuildDescriptionPath))

                // Check that there were no errors or warnings.
                results.checkNoDiagnostics()

                // Check that the delegate was passed build started and build ended events in the right place.
                results.checkCapstoneEvents()

                // Compare the tasks and make sure the cached tasks ran.
                let newDesc = results.buildDescriptionInfo.buildDescription
                #expect(firstDesc.tasks.count == newDesc.tasks.count)
                for task in newDesc.tasks {
                    results.check(event: .taskHadEvent(task, event: .started), precedes: .taskHadEvent(task, event: .completed))
                }

                return secondDesc
            }

            // Build again using the cached build description, and check results.
            let thirdDesc = try await tester.checkBuild(runDestination: .macOS) { results in
                var thirdDesc = results.buildDescription

                // Check that we got the BuildDescription in the expected way.
                #expect(results.buildDescriptionInfo.source == .onDiskCache)
                #expect(results.buildDescriptionInfo.inMemoryCacheSize == 0)
                #expect(results.buildDescriptionInfo.onDiskCacheSize(fs: tester.fs) == 2)

                // Make sure the files for "all" descriptions exist on disk.  (The first and third descriptions should be identical, but we can't directly confirm that; instead we compare that they did the same work below.)
                #expect(tester.fs.exists(firstDesc.manifestPath))
                #expect(tester.fs.exists(firstDesc.serializedBuildDescriptionPath))
                #expect(tester.fs.exists(secondDesc.manifestPath))
                #expect(tester.fs.exists(secondDesc.serializedBuildDescriptionPath))
                #expect(tester.fs.exists(thirdDesc.manifestPath))
                #expect(tester.fs.exists(thirdDesc.serializedBuildDescriptionPath))
                #expect(firstDesc.serializedBuildDescriptionPath == thirdDesc.serializedBuildDescriptionPath)
                #expect(firstDesc.manifestPath == thirdDesc.manifestPath)

                // Check that its signature is the same as the first one above (since we restored it from the cache), but different from the second one above.
                thirdDesc = results.buildDescription
                #expect(thirdDesc.signature == firstDesc.signature)
                #expect(thirdDesc.signature != secondDesc.signature)

                // Check that there were no errors or warnings.
                results.checkNoDiagnostics()

                // Check that the delegate was passed build started and build ended events in the right place.
                results.checkCapstoneEvents()

                // Compare the tasks and make sure the cached tasks ran.
                #expect(firstDesc.tasks.count == thirdDesc.tasks.count)
                if firstDesc.tasks.count == thirdDesc.tasks.count {
                    for i in 0..<firstDesc.tasks.count {
                        try compareRunTasks(firstDesc.tasks[i], thirdDesc.tasks[i], tasksShouldBeTheSameObject: false, results)
                    }
                }

                // Compare the task action maps.
                #expect(firstDesc.taskActionMap.count == thirdDesc.taskActionMap.count)
                if firstDesc.taskActionMap.count == thirdDesc.taskActionMap.count {
                    for (tool, oldAction) in firstDesc.taskActionMap {
                        if let newAction = thirdDesc.taskActionMap[tool] {
                            #expect(oldAction == newAction)
                        } else {
                            Issue.record("new description's taskActionMap does not have a TaskAction for tool: \(tool)")
                        }
                    }
                }

                // TODO: Compare errors and warnings.

                // Make sure there were only 2 configured targets deserialized among all the tasks, and that all of the configured targets in the build request are contained in the deserialized description.
                var targets = Set<ConfiguredTarget>()
                var targetRefs = Set<Ref<ConfiguredTarget>>()
                for task in thirdDesc.tasks {
                    if let target = task.forTarget, !task.isGate {
                        targets.insert(target)
                        targetRefs.insert(Ref(target))
                    }
                }
                // This check uses Refs because it is verifying that only 2 discrete objects were deserialized.
                #expect(targetRefs.count == 2)

                return thirdDesc
            }

            // Build yet again with a third set of overrides, to make sure we build a new set of tasks, and to check that files on disk were purged as expected.  This will cause 'secondDesc' to be purged, as it is the last-recently-used one.
            let fourthParameters = BuildParameters(configuration: "Debug", commandLineOverrides: ["OTHER_CFLAGS": "$(inherited) -DBAR"])
            let fourthBuildRequest = BuildRequest(parameters: fourthParameters, buildTargets: tester.workspace.projects[0].targets.map({ BuildRequest.BuildTargetInfo(parameters: fourthParameters, target: $0) }), dependencyScope: .workspace, continueBuildingAfterErrors: true, useParallelTargets: true, useImplicitDependencies: false, useDryRun: false)
            let fourthDesc = try await tester.checkBuild(parameters: fourthParameters, runDestination: .macOS, buildRequest: fourthBuildRequest) { results in
                let fourthDesc = results.buildDescription

                // Check that we got the BuildDescription in the expected way.
                #expect(results.buildDescriptionInfo.source == .new)
                #expect(results.buildDescriptionInfo.inMemoryCacheSize == 0)
                #expect(results.buildDescriptionInfo.onDiskCacheSize(fs: tester.fs) == 2)

                // Make sure the files for the first/third and fourth descriptions exist on disk, but that the files for the second description have been removed..
                #expect(tester.fs.exists(firstDesc.manifestPath))
                #expect(tester.fs.exists(firstDesc.serializedBuildDescriptionPath))
                #expect(!tester.fs.exists(secondDesc.manifestPath))
                #expect(!tester.fs.exists(secondDesc.serializedBuildDescriptionPath))
                #expect(tester.fs.exists(thirdDesc.manifestPath))
                #expect(tester.fs.exists(thirdDesc.serializedBuildDescriptionPath))
                #expect(tester.fs.exists(fourthDesc.manifestPath))
                #expect(tester.fs.exists(fourthDesc.serializedBuildDescriptionPath))

                // Check that there were no errors or warnings.
                results.checkNoDiagnostics()

                // Check that the delegate was passed build started and build ended events in the right place.
                results.checkCapstoneEvents()

                // Compare the tasks and make sure the cached tasks ran.
                let newDesc = results.buildDescriptionInfo.buildDescription
                #expect(firstDesc.tasks.count == newDesc.tasks.count)
                for task in newDesc.tasks {
                    results.check(event: .taskHadEvent(task, event: .started), precedes: .taskHadEvent(task, event: .completed))
                }

                return fourthDesc
            }

            _ = fourthDesc
        }
    }

    /// Builds with the description in memory, then does a null build with a tester that reads it back from disk, so
    /// every task's command line, environment and signature data come from the serialized task store.
    @Test(.requireSDKs(.macOS), .requireXcode16())
    func nullBuildFromOnDiskBuildDescription() async throws {
        let swiftVersion = try await self.swiftVersion
        try await withTemporaryDirectory { tmpDirPath in
            let testWorkspace = TestWorkspace(
                "Test",
                sourceRoot: tmpDirPath.join("Test"),
                projects: [
                    TestProject(
                        "aProject",
                        groupTree: TestGroup("Sources", children: [
                            TestFile("Bar.h"),
                            TestFile("Bar.m"),
                            TestFile("Baz.h"),
                            TestFile("Baz.m"),
                            TestFile("Quux.swift"),
                            TestFile("Crux.swift"),
                            TestFile("Info-Bar.plist"),
                        ]),
                        buildConfigurations: [TestBuildConfiguration("Debug", buildSettings: [
                            "PRODUCT_NAME": "$(TARGET_NAME)",
                            "ENABLE_SDK_IMPORTS": "NO",
                        ])],
                        targets: [
                            TestStandardTarget(
                                "Bar", type: .framework,
                                buildConfigurations: [TestBuildConfiguration("Debug", buildSettings: [
                                    "INFOPLIST_FILE": "Info-Bar.plist",
                                    "DEFINES_MODULE": "YES",
                                    "CLANG_ENABLE_MODULES": "YES",
                                    "SWIFT_VERSION": swiftVersion,
                                ])],
                                buildPhases: [
                                    TestHeadersBuildPhase([
                                        TestBuildFile("Bar.h", headerVisibility: .public),
                                        TestBuildFile("Baz.h", headerVisibility: .public),
                                    ]),
                                    TestSourcesBuildPhase(["Bar.m", "Baz.m", "Quux.swift", "Crux.swift"]),
                                ]),
                        ])
                ])
            let tester = try await BuildOperationTester(getCore(), testWorkspace, simulated: false)
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Bar.h")) { $0 <<< "#include \"Baz.h\"\n" }
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Bar.m")) { _ in }
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Baz.h")) { _ in }
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Baz.m")) { _ in }
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Quux.swift")) { _ in }
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Crux.swift")) { _ in }
            try await tester.fs.writePlist(testWorkspace.sourceRoot.join("aProject/Info-Bar.plist"), .plDict(["key": .plString("value")]))

            try await tester.checkBuild(runDestination: .macOS, persistent: true) { results in
                #expect(results.buildDescriptionInfo.source == .new)
                results.checkNoDiagnostics()
            }

            let reloading = try await BuildOperationTester(getCore(), testWorkspace, simulated: false, buildDescriptionMaxCacheSize: (inMemory: 0, onDisk: 2))
            reloading.userPreferences = reloading.userPreferences.with(enableBuildSystemCaching: false)
            try await reloading.checkNullBuild(runDestination: .macOS, persistent: true) { results in
                #expect(results.buildDescriptionInfo.source == .onDiskCache)
            }
        }
    }

    @Test(.requireSDKs(.iOS, "iphonesimulator"))
    func overridingDeviceSDKInvalidatesSimulatorBuildDescription() async throws {
        try await withTemporaryDirectory { tmp in
            let core = try await getCore()
            let overrides = tmp.join("Overrides")
            let device = overrides.join("iPhoneOS.sdk")
            let tester = try await BuildOperationTester(core, getTestWorkspace(in: tmp), simulated: false)
            tester.userInfo.processEnvironment["XCODE_OVERRIDING_SDKS_DIRECTORY"] = overrides.str
            let parameters = BuildParameters(configuration: "Debug", overrides: [
                "SDKROOT": "iphonesimulator",
                "OTHER_SWIFT_FLAGS": "-I$(CORRESPONDING_DEVICE_SDK_DIR)",
            ])
            try await tester.checkBuildDescription(parameters, runDestination: .iOSSimulator) { results in
                results.checkNoDiagnostics()
            }
            let pendingRequest = BuildRequestContext(workspaceContext: tester.workspaceContext)
            try localFS.createDirectory(device, recursive: true)
            try localFS.copy(core.loadSDK(.iOS).path.join("SDKSettings.plist"), to: device.join("SDKSettings.plist"))
            let deviceParameters = BuildParameters(configuration: "Debug", overrides: ["SDKROOT": "iphoneos"])
            #expect(pendingRequest.getCachedSettings(deviceParameters, target: tester.workspace.projects[0].targets[0]).sdk?.path == device)
            try await tester.checkBuildDescription(parameters, runDestination: .iOSSimulator) { results in
                #expect(results.buildDescriptionInfo.source == .new)
                results.checkTask(.matchRuleType("SwiftDriver Compilation")) { task in
                    task.checkCommandLineContains("-I\(device.str)")
                }
                results.checkNoDiagnostics()
            }
            try localFS.write(device.join("SDKSettings.plist"), contents: "<broken>")
            let byPath = BuildParameters(configuration: "Debug", overrides: ["SDKROOT": device.str])
            _ = BuildRequestContext(workspaceContext: tester.workspaceContext).getCachedSettings(byPath, target: tester.workspace.projects[0].targets[0])
            try await tester.checkBuildDescription(parameters, runDestination: .iOSSimulator) { results in
                results.checkError(.contains("unable to load SDK: 'SDKSettings.plist' was malformed"))
                results.checkNoDiagnostics()
            }
        }
    }

    @Test(.requireSDKs(.iOS, "iphonesimulator"))
    func deviceSDKVersionSelectsSimulatorSDK() async throws {
        try await withTemporaryDirectory { tmp in
            let core = try await getCore()
            let device = tmp.join("Device.sdk")
            let overrides = tmp.join("Overrides")
            let simulator = try #require(core.sdkRegistry.lookup("iphonesimulator"))
            var metadata = try #require(PropertyList.fromPath(simulator.path.join("SDKSettings.plist"), fs: localFS).dictValue)
            for version in ["27.1", "27.2"] {
                metadata["CanonicalName"] = .plString("iphonesimulator\(version)")
                metadata["Version"] = .plString(version)
                try await writeSDK(name: "Simulator\(version).sdk", parentDir: overrides, settings: metadata)
            }
            let tester = try await BuildOperationTester(core, getTestWorkspace(in: tmp), simulated: false)
            tester.userInfo.processEnvironment["XCODE_OVERRIDING_SDKS_DIRECTORY"] = overrides.str
            let parameters = BuildParameters(configuration: "Debug", overrides: [
                "SDKROOT": device.str,
                "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator",
            ])
            var deviceMetadata = try #require(PropertyList.fromPath(core.loadSDK(.iOS).path.join("SDKSettings.plist"), fs: localFS).dictValue)
            for version in ["27.1", "27.2"] {
                deviceMetadata["Version"] = .plString(version)
                try await writeSDK(name: device.basename, parentDir: tmp, settings: deviceMetadata)
                try await tester.checkBuildDescription(parameters, runDestination: .iOSSimulator) { results in
                    #expect(results.buildDescriptionInfo.source == .new)
                    results.checkTask(.matchRuleType("SwiftDriver Compilation")) { task in
                        task.checkCommandLineContains(overrides.join("Simulator\(version).sdk").str)
                    }
                    results.checkNoDiagnostics()
                }
            }

            let root = tester.workspace.projects[0].sourceRoot
            try localFS.createDirectory(root, recursive: true)
            let current = root.join("CurrentSDK")
            let relative = BuildParameters(configuration: "Debug", overrides: ["SDKROOT": current.basename])
            for version in ["27.1", "27.2"] {
                let sdk = overrides.join("Simulator\(version).sdk")
                try localFS.symlink(current, target: sdk)
                try await tester.checkBuildDescription(relative, runDestination: .iOSSimulator) { results in
                    results.checkTask(.matchRuleType("SwiftDriver Compilation")) { task in
                        task.checkCommandLineContains(sdk.str)
                    }
                    results.checkNoDiagnostics()
                }
                try localFS.move(current, to: root.join("Link\(version)"))
            }
        }
    }

    @Test(.requireSDKs(.macOS), arguments: [false, true])
    func firstProjectCacheDirectoryInputs(useArena: Bool) async throws {
        try await withTemporaryDirectory { tmp in
            let sdk = tmp.join("Additional.sdk")
            try await writeSDK(name: sdk.basename, parentDir: tmp, settings: ["CanonicalName": "example1.0", "IsBaseSDK": "NO"])
            let first = TestProject("First", groupTree: TestGroup("Sources", children: [TestFile("First.xcconfig")]), buildConfigurations: [
                TestBuildConfiguration("Debug", baseConfig: "First.xcconfig", buildSettings: ["ADDITIONAL_SDKS": sdk.str]),
            ], targets: [])
            let second = TestProject("Second", groupTree: TestGroup("Sources"), targets: [
                TestStandardTarget("Tool", type: .commandLineTool, buildConfigurations: [
                    TestBuildConfiguration("Debug", buildSettings: ["PRODUCT_NAME": "$(TARGET_NAME)", "CODE_SIGNING_ALLOWED": "NO"]),
                ]),
            ])
            let tester = try await BuildOperationTester(getCore(), TestWorkspace("Workspace", sourceRoot: tmp, projects: [first, second]), simulated: false)
            let config = tester.workspace.projects[0].sourceRoot.join("First.xcconfig")
            try localFS.createDirectory(config.dirname, recursive: true)
            try localFS.write(config, contents: "OTHER_CFLAGS = -DONE")
            let parameters = BuildParameters(configuration: "Debug", arena: useArena ? .buildArena(derivedDataRoot: tmp.join("DerivedData")) : nil)
            let target = tester.workspace.projects[1].targets[0]
            let overrides = tmp.join("Workspace.xcconfig")
            let firstCache = tmp.join("first-cache")
            try localFS.write(overrides, contents: ByteString(encodingAsUTF8: "BUILD_DESCRIPTION_CACHE_DIR = \(firstCache.str)"))
            let requestParameters = BuildParameters(configuration: "Debug", commandLineConfigOverridesPath: overrides, arena: parameters.arena)
            let request = BuildRequest(parameters: requestParameters, buildTargets: [.init(parameters: parameters, target: target)], continueBuildingAfterErrors: false, useParallelTargets: true, useImplicitDependencies: false, useDryRun: false)
            func checkDescription(_ expected: BuildDescriptionRetrievalSource, in cache: Path) async throws {
                try await tester.checkBuildDescription(runDestination: .macOS, buildRequest: request) { results in
                    #expect(results.buildDescriptionInfo.source == expected)
                    #expect(cache.isAncestor(of: results.buildDescriptionInfo.buildDescription.manifestPath))
                    results.checkNoDiagnostics()
                }
            }

            try await checkDescription(.new, in: firstCache)
            try await checkDescription(.inMemoryCache, in: firstCache)
            try localFS.write(config, contents: "OTHER_CFLAGS = -DSECOND")
            try await checkDescription(useArena ? .inMemoryCache : .new, in: firstCache)
            try localFS.write(sdk.join("SDKSettings.json"), contents: "{}")
            try await checkDescription(useArena ? .inMemoryCache : .new, in: firstCache)

            let movedCache = tmp.join("moved-cache-directory")
            try localFS.write(overrides, contents: ByteString(encodingAsUTF8: "BUILD_DESCRIPTION_CACHE_DIR = \(movedCache.str)"))
            try await checkDescription(.new, in: movedCache)
            try await checkDescription(.inMemoryCache, in: movedCache)
        }
    }

    @Test(.requireSDKs(.macOS))
    func indexOverlayUsesRequestSettings() async throws {
        try await withTemporaryDirectory { tmp in
            let project = TestProject("Project", groupTree: TestGroup("Sources"), targets: [
                TestStandardTarget("Tool", type: .commandLineTool, buildConfigurations: [
                    TestBuildConfiguration("Debug", buildSettings: ["PRODUCT_NAME": "$(TARGET_NAME)", "CODE_SIGNING_ALLOWED": "NO", "SUPPORTED_PLATFORMS": "macosx", "SDKROOT": "macosx", "ALWAYS_SEARCH_USER_PATHS": "NO"]),
                ]),
            ])
            let tester = try await BuildOperationTester(getCore(), TestWorkspace("Workspace", sourceRoot: tmp, projects: [project]), simulated: false)
            let overrides = tmp.join("Index.xcconfig")
            let arena = ArenaInfo.indexBuildArena(derivedDataRoot: tmp.join("DerivedData"))
            let parameters = BuildParameters(action: .indexBuild, configuration: "Debug", activeRunDestination: .macOS, arena: arena)
            let requestParameters = BuildParameters(action: .indexBuild, configuration: "Debug", activeRunDestination: .macOS, commandLineConfigOverridesPath: overrides, arena: arena)
            let target = tester.workspace.projects[0].targets[0]
            let request = BuildRequest(parameters: requestParameters, buildTargets: [.init(parameters: parameters, target: target)], continueBuildingAfterErrors: false, useParallelTargets: true, useImplicitDependencies: false, useDryRun: false, buildCommand: .prepareForIndexing(buildOnlyTheseTargets: [target], enableIndexBuildArena: true))
            for name in ["Products", "UpdatedProducts"] {
                let products = tmp.join(name)
                try localFS.write(overrides, contents: ByteString(encodingAsUTF8: "SYMROOT = \(products.str)"))
                try await tester.checkBuildDescription(runDestination: .macOS, buildRequest: request) { results in
                    #expect(results.buildDescriptionInfo.source == .new)
                    try results.checkTask(.matchRuleType("WriteAuxiliaryFile"), .matchRuleItemBasename("index-overlay.yaml")) { task in
                        let input = try #require((task.action as? AuxiliaryFileTaskAction)?.context.input)
                        let overlay = try localFS.read(input).asString
                        #expect(overlay.contains(products.str))
                    }
                    results.checkNoDiagnostics()
                }
            }
        }
    }

    @Test(.requireSDKs(.macOS))
    func linkageUsesProjectSettingsOutsideTheBuiltConfiguration() async throws {
        try await withTemporaryDirectory { tmp in
            let library = TestProject("Framework", groupTree: TestGroup("Sources", children: [TestFile("Debug.xcconfig")]), buildConfigurations: [
                TestBuildConfiguration("Debug", baseConfig: "Debug.xcconfig"),
                TestBuildConfiguration("Release", buildSettings: ["PRODUCT_NAME": "Library", "CODE_SIGNING_ALLOWED": "NO"]),
            ], targets: [
                TestStandardTarget("Library", type: .framework, buildConfigurations: [
                    TestBuildConfiguration("Debug", buildSettings: ["PRODUCT_NAME": "Library"]),
                    TestBuildConfiguration("Release", impartedBuildProperties: .init(buildSettings: ["OTHER_CFLAGS": "-DLINKED_LIBRARY"])),
                ], productReferenceName: "$(PRODUCT_NAME).framework"),
            ])
            let tool = TestProject("App", groupTree: TestGroup("Sources", children: [TestFile("main.c"), TestFile("Library.framework")]), targets: [
                TestStandardTarget("Tool", type: .commandLineTool, buildConfigurations: [
                    TestBuildConfiguration("Debug", buildSettings: ["IMPLICIT_DEPENDENCY_DOMAIN": "Common", "PRODUCT_NAME": "Tool", "CODE_SIGNING_ALLOWED": "NO", "CLANG_USE_RESPONSE_FILE": "NO", "CLANG_ENABLE_EXPLICIT_MODULES": "NO"]),
                ], buildPhases: [
                    TestSourcesBuildPhase(["main.c"]),
                    TestFrameworksBuildPhase(["Library.framework"]),
                ], dependencies: ["Library"]),
            ])
            let tester = try await BuildOperationTester(getCore(), TestWorkspace("Workspace", sourceRoot: tmp, projects: [library, tool]), simulated: false)
            let config = tester.workspace.projects[0].sourceRoot.join("Debug.xcconfig")
            try localFS.createDirectory(config.dirname, recursive: true)
            let arena = ArenaInfo.buildArena(derivedDataRoot: tmp.join("DerivedData"))
            let debug = BuildParameters(configuration: "Debug", arena: arena)
            let release = BuildParameters(configuration: "Release", arena: arena)
            let request = BuildRequest(parameters: debug, buildTargets: [
                .init(parameters: debug, target: tester.workspace.projects[1].targets[0]),
                .init(parameters: release, target: tester.workspace.projects[0].targets[0]),
            ], continueBuildingAfterErrors: false, useParallelTargets: true, useImplicitDependencies: false, useDryRun: false)
            for domain in ["Common", "Unrelated"] {
                try localFS.write(config, contents: ByteString(encodingAsUTF8: "IMPLICIT_DEPENDENCY_DOMAIN = \(domain)"))
                try await tester.checkBuildDescription(runDestination: .macOS, buildRequest: request) { results in
                    #expect(results.buildDescriptionInfo.source == .new)
                    results.checkTask(.matchRuleType("CompileC"), .matchRuleItemBasename("main.c")) { task in
                        #expect(task.commandLineAsStrings.contains("-DLINKED_LIBRARY") == (domain == "Common"))
                    }
                    results.checkNoDiagnostics()
                }
            }
        }
    }

    @Test(.requireSDKs(.macOS))
    func externalSDKDiagnosticsFollowSelectedTargets() async throws {
        try await withTemporaryDirectory { tmp in
            let sdk = tmp.join("Broken.sdk")
            try localFS.createDirectory(sdk)
            try localFS.write(sdk.join("SDKSettings.plist"), contents: "<broken>")
            let overridden = tmp.join("Overridden.sdk")
            try localFS.copy(sdk, to: overridden)
            let project = TestProject("Project", groupTree: TestGroup("Sources"), buildConfigurations: [
                TestBuildConfiguration("Debug", buildSettings: ["PRODUCT_NAME": "$(TARGET_NAME)"]),
            ], targets: [
                TestStandardTarget("Tool", type: .commandLineTool, buildConfigurations: [
                    TestBuildConfiguration("Debug", buildSettings: ["SDKROOT": overridden.str, "OTHER_LDFLAGS": "-framework Foundation", "CODE_SIGNING_ALLOWED": "NO"]),
                ]),
                TestStandardTarget("Candidate", type: .staticLibrary, buildConfigurations: [
                    TestBuildConfiguration("Debug", buildSettings: ["ADDITIONAL_SDKS": sdk.str]),
                ], productReferenceName: "lib$(PRODUCT_NAME).a"),
                TestStandardTarget("AlsoUsesSDK", type: .staticLibrary, buildConfigurations: [
                    TestBuildConfiguration("Debug", buildSettings: ["ADDITIONAL_SDKS": sdk.str]),
                ], dependencies: ["Candidate"]),
            ])
            let tester = try await BuildOperationTester(getCore(), TestWorkspace("Workspace", sourceRoot: tmp, projects: [project]), simulated: false)
            let parameters = BuildParameters(configuration: "Debug", activeRunDestination: .macOS, commandLineOverrides: ["SDKROOT": "macosx"])
            func request(_ target: Target) -> BuildRequest {
                BuildRequest(parameters: parameters, buildTargets: [.init(parameters: parameters, target: target)], continueBuildingAfterErrors: false, useParallelTargets: true, useImplicitDependencies: true, useDryRun: false)
            }
            let targets = tester.workspace.projects[0].targets
            try await tester.checkBuildDescription(runDestination: .macOS, buildRequest: request(targets[0])) { results in
                results.checkNoDiagnostics()
            }
            try localFS.write(overridden.join("SDKSettings.json"), contents: "{}")
            try localFS.write(sdk.join("SDKSettings.json"), contents: "{}")
            try await tester.checkBuildDescription(runDestination: .macOS, buildRequest: request(targets[0])) { results in
                #expect(results.buildDescriptionInfo.source != .new)
                results.checkNoDiagnostics()
            }
            try await tester.checkBuildDescription(runDestination: .macOS, buildRequest: request(targets[1])) { results in
                results.checkWarning(.contains("unable to load SDK: 'SDKSettings.plist' was malformed"))
                results.checkNoDiagnostics()
            }
            try await localFS.writePlist(sdk.join("SDKSettings.plist"), .plDict([
                "CanonicalName": "example1.0",
                "IsBaseSDK": "NO",
                "DefaultProperties": .plDict(["MACOSX_DEPLOYMENT_TARGET": "13.0"]),
            ]))
            #expect(tester.workspaceContext.sdkRegistry.lookup(sdk)?.canonicalName == "example1.0")
            try await tester.checkBuildDescription(runDestination: .macOS, buildRequest: request(targets[2])) { results in
                results.checkWarning(.contains("setting 'MACOSX_DEPLOYMENT_TARGET' is not allowed in sparse SDK"))
                results.checkNoDiagnostics()
            }
        }
    }

    @Test(.requireSDKs(.macOS))
    func namedSDKSelectionAffectsBuildDescription() async throws {
        try await withTemporaryDirectory { tmp in
            let core = try await getCore()
            let first = tmp.join("First.sdk")
            let second = tmp.join("Second.sdk")
            for path in [first, second] {
                try await writeSDK(name: path.basename, parentDir: tmp, settings: ["CanonicalName": "example1.0", "IsBaseSDK": "NO"])
            }
            func library(_ name: String, sdk: String, dependencies: [TestTargetDependency] = []) -> TestStandardTarget {
                TestStandardTarget(name, type: .staticLibrary, buildConfigurations: [
                    TestBuildConfiguration("Debug", buildSettings: ["PRODUCT_NAME": "$(TARGET_NAME)", "ADDITIONAL_SDKS": sdk]),
                ], dependencies: dependencies)
            }
            let project = TestProject("Project", groupTree: TestGroup("Sources"), targets: [
                library("Named", sdk: "example1.0", dependencies: ["First", "Second"]),
                library("First", sdk: first.str),
                library("Second", sdk: second.str),
            ])
            let tester = try await BuildOperationTester(core, TestWorkspace("Workspace", sourceRoot: tmp, projects: [project]), simulated: false)
            for path in [first, second] {
                let context = WorkspaceContext(core: core, workspace: tester.workspace, processExecutionCache: .sharedForTesting)
                context.updateUserInfo(tester.userInfo)
                context.updateSystemInfo(tester.systemInfo)
                let broken = tmp.join("Broken-\(path.basename)")
                try localFS.createDirectory(broken)
                try localFS.write(broken.join("SDKSettings.plist"), contents: "<broken>")
                let previous = context.sdkRegistry
                #expect(previous.lookup(broken) == nil)
                #expect(previous.lookup(path)?.path == path)
                let parameters = BuildParameters(configuration: "Debug", activeRunDestination: .macOS)
                let settings = BuildRequestContext(workspaceContext: context).getCachedSettings(parameters, target: tester.workspace.projects[0].targets[0])
                #expect(settings.sparseSDKs.map(\.path) == [path])
                try await tester.checkBuildDescription(parameters, runDestination: .macOS, workspaceContext: context) { results in
                    #expect(results.buildDescriptionInfo.source == .new)
                    results.checkNoDiagnostics()
                }
                let unrelated = tmp.join("Unrelated-\(path.basename)")
                try await writeSDK(name: unrelated.basename, parentDir: tmp, settings: ["CanonicalName": "unrelated1.0"])
                #expect(context.sdkRegistry.lookup(unrelated) != nil)
                try localFS.write(unrelated.join("SDKSettings.json"), contents: "{}")
                try await localFS.writePlist(broken.join("SDKSettings.plist"), ["CanonicalName": "example1.0", "IsBaseSDK": "NO"])
                func selectedPaths() -> [Path] {
                    BuildRequestContext(workspaceContext: context).getCachedSettings(parameters, target: tester.workspace.projects[0].targets[0]).sparseSDKs.map(\.path)
                }
                #expect(selectedPaths() == [path])
                let late = tmp.join("Late-\(path.basename)")
                try await writeSDK(name: late.basename, parentDir: tmp, settings: ["CanonicalName": "late1.0"])
                let other = tmp.join("Other-\(path.basename)")
                try await writeSDK(name: other.basename, parentDir: tmp, settings: ["CanonicalName": "late1.0"])
                let current = context.sdkRegistry
                #expect(previous.lookup(late) != nil)
                #expect(current.lookup(other)?.path == other)
                #expect(current.lookup(late)?.path == late)
                #expect(context.sdkRegistry.lookup("late1.0")?.path == late)
                let moved = tmp.join("Removed")
                try localFS.move(path, to: moved)
                #expect(selectedPaths() == [path == first ? second : first])
                try localFS.move(moved, to: path)
                #expect(selectedPaths() == [path])
            }
        }
    }

    @Test(.requireSDKs(.macOS))
    func externalSDKChangeInvalidatesOnDiskBuildDescription() async throws {
        try await withTemporaryDirectory { tmp in
            let core = try await getCore()
            let installed = core.loadSDK(.macOS).path
            let sdk = tmp.join("External.sdk")
            try localFS.createDirectory(sdk)
            for name in ["SDKSettings.plist", "SDKSettings.json"] {
                try localFS.copy(installed.join(name), to: sdk.join(name))
            }
            for name in ["System", "usr"] {
                try localFS.symlink(sdk.join(name), target: installed.join(name))
            }
            let tester = try await BuildOperationTester(core, getTestWorkspace(in: tmp), simulated: false, buildDescriptionMaxCacheSize: (inMemory: 0, onDisk: 2))
            let link = tmp.join("Current.sdk")
            try localFS.symlink(link, target: installed)
            let parameters = BuildParameters(configuration: "Debug", overrides: [
                "SDKROOT": link.str,
                "OTHER_SWIFT_FLAGS": "-DTEST_SDK_$(SDK_VERSION_ACTUAL)",
            ])
            try await tester.checkBuildDescription(parameters, runDestination: .macOS) { results in
                results.checkNoDiagnostics()
            }
            try localFS.move(link, to: tmp.join("Previous.sdk"))
            try localFS.symlink(link, target: sdk)
            let first = try await tester.checkBuildDescription(parameters, runDestination: .macOS) { results in
                results.checkNoDiagnostics()
                #expect(results.buildDescriptionInfo.source == .new)
                return results.buildDescription.signature
            }
            let other = BuildParameters(configuration: "Debug", overrides: ["SDKROOT": tmp.join("Previous.sdk").str])
            try await tester.checkBuildDescription(other, runDestination: .macOS) { results in
                results.checkNoDiagnostics()
            }
            try await tester.checkBuildDescription(parameters, runDestination: .macOS) { results in
                #expect(results.buildDescriptionInfo.source == .onDiskCache)
                let graph = await TargetBuildGraph(workspaceContext: tester.workspaceContext, buildRequest: results.buildRequest, buildRequestContext: results.buildRequestContext)
                let request = BuildPlanRequest(workspaceContext: tester.workspaceContext, buildRequest: results.buildRequest, buildRequestContext: results.buildRequestContext, buildGraph: graph, provisioningInputs: [:])
                try localFS.append(sdk.join("SDKSettings.json"), contents: "\n")
                #expect(try BuildDescriptionSignature.buildDescriptionSignature(request, cacheDir: tmp) == first)
            }
            try await tester.checkBuildDescription(parameters, runDestination: .macOS) { results in
                #expect(results.buildDescriptionInfo.source == .new)
                #expect(results.buildDescription.signature != first)
                results.checkNoDiagnostics()
            }
            let plist = sdk.join("SDKSettings.plist")
            var metadata = try #require(PropertyList.fromPath(plist, fs: localFS).dictValue)
            metadata["Version"] = "27.2.9"
            try await localFS.writePlist(plist, metadata)
            try await tester.checkBuildDescription(parameters, runDestination: .macOS) { results in
                #expect(results.buildDescriptionInfo.source == .new)
                results.checkTask(.matchRuleType("SwiftDriver Compilation")) { task in
                    task.checkCommandLineContains("-DTEST_SDK_270209")
                }
                results.checkNoDiagnostics()
            }
        }
    }

    /// Generate a `BuildDescription` from our test workspace, build it, and check results.  Then try doing it again to make sure we can use the results loaded from the on-disk cache.
    @Test(.requireSDKs(.macOS), .requireXcode16())
    func inMemoryBuildDescriptionCache() async throws {
        try await withTemporaryDirectory { tmpDirPath in
            let testWorkspace = try await getTestWorkspace(in: tmpDirPath)

            // Use an in-memory cache.
            let tester = try await BuildOperationTester(getCore(), testWorkspace, simulated: false)

            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/main.c")) { stream in
                stream <<< "int main() { return 0; }\n"
            }
            try await tester.fs.writePlist(testWorkspace.sourceRoot.join("aProject/Info-Foo.plist"), .plDict(["key": .plString("value")]))
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Bar.h"))  { $0 <<< "#include \"Baz.h\"\n" }
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Bar.m")) { _ in }
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Baz.h"))  { _ in }
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Baz.m")) { _ in }
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Quux.swift")) { _ in }
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Crux.swift")) { _ in }
            try await tester.fs.writePlist(testWorkspace.sourceRoot.join("aProject/Info-Bar.plist"), .plDict(["key": .plString("value")]))

            // This test is explicitly testing results after reading the description from disk, so disable caching
            tester.userPreferences = tester.userPreferences.with(enableBuildSystemCaching: false)

            // Create a new build description, build from it, and check results.
            let firstDesc = try await tester.checkBuild(runDestination: .macOS) { results in
                // Check that we got the BuildDescription in the expected way.
                #expect(results.buildDescriptionInfo.source == .new)
                #expect(results.buildDescriptionInfo.inMemoryCacheSize == 1)
                #expect(results.buildDescriptionInfo.onDiskCacheSize(fs: tester.fs) == 1)

                // Check that there were no errors or warnings.
                results.checkNoDiagnostics()

                // Check that the delegate was passed build started and build ended events in the right place.
                results.checkCapstoneEvents()

                // Save the build description for later use.
                let firstDesc = results.buildDescription

                // FIXME: We should be running swift-stdlib-tool for the app here, since the framework contains Swift, but presently it breaks due to <rdar://problem/28343103> [Swift Build] Build failure when building a Swift app (swift-stdlib-tool issue?)

                // Do some checking of the results to make sure we got the commands we expect.
                #expect(results.checkTasks(.matchRuleType("MkDir")) { $0 }.count == 9)
                #expect(results.checkTasks(.matchRuleType("WriteAuxiliaryFile")) { $0 }.count == 31)
                #expect(results.checkTasks(.matchRuleType("SymLink")) { $0 }.count == 6)
                #expect(results.checkTasks(.matchRuleType("ProcessInfoPlistFile")) { $0 }.count == 2)
                #expect(results.checkTasks(.matchRuleType("CompileC")) { $0 }.count == 5)
                #expect(results.checkTasks(.matchRuleType("SwiftDriver")) { $0 }.count == 1)
                #expect(results.checkTasks(.matchRuleType("SwiftDriver Compilation Requirements")) { $0 }.count == 1)
                #expect(results.checkTasks(.matchRuleType("SwiftDriver Compilation")) { $0 }.count == 1)
                #expect(results.checkTasks(.matchRuleType("SwiftCompile")) { $0 }.count == 2)
                #expect(results.checkTasks(.matchRuleType("SwiftEmitModule")) { $0 }.count == 1)
                #expect(results.checkTasks(.matchRuleType("SwiftMergeGeneratedHeaders")) { $0 }.count == 1)
                #expect(results.checkTasks(.matchRuleType("Ld")) { $0 }.count == 2)
                #expect(results.checkTasks(.matchRuleType("CpHeader")) { $0 }.count == 2)
                #expect(results.checkTasks(.matchRuleType("Copy")) { $0 }.count == 6)
                #expect(results.checkTasks(.matchRuleType("Touch")) { $0 }.count == 2)
                #expect(results.checkTasks(.matchRuleType("RegisterWithLaunchServices")) { $0 }.count == 1)

                return firstDesc
            }

            // Build again using the cached build description, and check results.
            let secondDesc = try await tester.checkBuild(runDestination: .macOS) { results in
                // Check that we got the BuildDescription in the expected way.
                #expect(results.buildDescriptionInfo.source == .inMemoryCache)
                #expect(results.buildDescriptionInfo.inMemoryCacheSize == 1)
                #expect(results.buildDescriptionInfo.onDiskCacheSize(fs: tester.fs) == 1)

                // Check that its signature is the same as the first one above (since we restored it from the cache), but different from the second one above.
                #expect(results.buildDescription.signature == firstDesc.signature)

                // Check that there were no errors or warnings.
                results.checkNoDiagnostics()

                // Check that the delegate was passed build started and build ended events in the right place.
                results.checkCapstoneEvents()

                // Compare the tasks and make sure the cached tasks ran.
                let secondDesc = results.buildDescription
                #expect(firstDesc.tasks.count == secondDesc.tasks.count)
                if firstDesc.tasks.count == secondDesc.tasks.count {
                    for i in 0..<firstDesc.tasks.count {
                        try compareRunTasks(firstDesc.tasks[i], secondDesc.tasks[i], tasksShouldBeTheSameObject: true, results)
                    }
                }

                // Compare the task action maps.
                #expect(firstDesc.taskActionMap.count == secondDesc.taskActionMap.count)
                if firstDesc.taskActionMap.count == secondDesc.taskActionMap.count {
                    for (tool, oldAction) in firstDesc.taskActionMap {
                        if let newAction = secondDesc.taskActionMap[tool] {
                            #expect(oldAction == newAction)
                        } else {
                            Issue.record("new description's taskActionMap does not have a TaskAction for tool: \(tool)")
                        }
                    }
                }

                // TODO: Compare errors and warnings.

                // Make sure there were only 2 configured targets deserialized among all the tasks, and that all of the configured targets in the build request are contained in the deserialized description.
                var targets = Set<ConfiguredTarget>()
                var targetRefs = Set<Ref<ConfiguredTarget>>()
                for task in secondDesc.tasks {
                    if let target = task.forTarget, !task.isGate {
                        targets.insert(target)
                        targetRefs.insert(Ref(target))
                    }
                }
                // This check uses Refs because it is verifying that only 2 discrete objects were deserialized.
                #expect(targetRefs.count == 2)

                return secondDesc
            }

            // Blow away the build manifest file and rebuild.
            try localFS.remove(secondDesc.manifestPath)
            try await tester.checkBuild(runDestination: .macOS) { results in
                // Check that we got the BuildDescription in the expected way.
                #expect(results.buildDescriptionInfo.source == .new)

                // Check that there were no errors or warnings.
                results.checkNoDiagnostics()
            }
        }
    }

    /// Generate a `BuildDescription` from our test workspace, build it, and check results.  Then try doing it again to make sure we can use the cached build system object
    @Test(.requireSDKs(.macOS), .requireXcode16())
    func buildDescriptionUseInBuildSystemCaching() async throws {
        try await withTemporaryDirectory { tmpDirPath in
            let testWorkspace = try await getTestWorkspace(in: tmpDirPath)

            // Use an in-memory cache.
            let tester = try await BuildOperationTester(getCore(), testWorkspace, simulated: false)

            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/main.c")) { stream in
                stream <<< "int main() { return 0; }\n"
            }
            try await tester.fs.writePlist(testWorkspace.sourceRoot.join("aProject/Info-Foo.plist"), .plDict(["key": .plString("value")]))
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Bar.h"))  { $0 <<< "#include \"Baz.h\"\n" }
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Bar.m")) { _ in }
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Baz.h"))  { _ in }
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Baz.m")) { _ in }
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Quux.swift")) { _ in }
            try await tester.fs.writeFileContents(testWorkspace.sourceRoot.join("aProject/Crux.swift")) { _ in }
            try await tester.fs.writePlist(testWorkspace.sourceRoot.join("aProject/Info-Bar.plist"), .plDict(["key": .plString("value")]))

            // This test is explicitly testing cached build system objects, so enable caching
            tester.userPreferences = tester.userPreferences.with(enableBuildSystemCaching: true)

            // Create a new build description, build from it, and check results.
            let firstDesc = try await tester.checkBuild(runDestination: .macOS) { results in
                // Check that we got the BuildDescription in the expected way.
                #expect(results.buildDescriptionInfo.source == .new)
                #expect(results.buildDescriptionInfo.inMemoryCacheSize == 1)
                #expect(results.buildDescriptionInfo.onDiskCacheSize(fs: tester.fs) == 1)

                // Check that there were no errors or warnings.
                results.checkNoDiagnostics()

                // Check that the delegate was passed build started and build ended events in the right place.
                results.checkCapstoneEvents()

                // Save the build description for later use.
                let firstDesc = results.buildDescription

                // FIXME: We should be running swift-stdlib-tool for the app here, since the framework contains Swift, but presently it breaks due to <rdar://problem/28343103> [Swift Build] Build failure when building a Swift app (swift-stdlib-tool issue?)

                // Do some checking of the results to make sure we got the commands we expect.
                #expect(results.checkTasks(.matchRuleType("MkDir")) { $0 }.count == 9)
                #expect(results.checkTasks(.matchRuleType("WriteAuxiliaryFile")) { $0 }.count == 31)
                #expect(results.checkTasks(.matchRuleType("SymLink")) { $0 }.count == 6)
                #expect(results.checkTasks(.matchRuleType("ProcessInfoPlistFile")) { $0 }.count == 2)
                #expect(results.checkTasks(.matchRuleType("CompileC")) { $0 }.count == 5)
                #expect(results.checkTasks(.matchRuleType("SwiftDriver")) { $0 }.count == 1)
                #expect(results.checkTasks(.matchRuleType("SwiftDriver Compilation Requirements")) { $0 }.count == 1)
                #expect(results.checkTasks(.matchRuleType("SwiftDriver Compilation")) { $0 }.count == 1)
                #expect(results.checkTasks(.matchRuleType("SwiftCompile")) { $0 }.count == 2)
                #expect(results.checkTasks(.matchRuleType("SwiftEmitModule")) { $0 }.count == 1)
                #expect(results.checkTasks(.matchRuleType("SwiftMergeGeneratedHeaders")) { $0 }.count == 1)
                #expect(results.checkTasks(.matchRuleType("Ld")) { $0 }.count == 2)
                #expect(results.checkTasks(.matchRuleType("CpHeader")) { $0 }.count == 2)
                #expect(results.checkTasks(.matchRuleType("Copy")) { $0 }.count == 6)
                #expect(results.checkTasks(.matchRuleType("Touch")) { $0 }.count == 2)
                #expect(results.checkTasks(.matchRuleType("RegisterWithLaunchServices")) { $0 }.count == 1)

                return firstDesc
            }

            // Build again using the cached build description, and check results.
            let secondDesc = try await tester.checkBuild(runDestination: .macOS) { results in
                // Check that we got the BuildDescription in the expected way.
                #expect(results.buildDescriptionInfo.source == .inMemoryCache)
                #expect(results.buildDescriptionInfo.inMemoryCacheSize == 1)
                #expect(results.buildDescriptionInfo.onDiskCacheSize(fs: tester.fs) == 1)

                // Check that its signature is the same as the first one above (since we restored it from the cache), but different from the second one above.
                let secondDesc = results.buildDescription
                #expect(secondDesc.signature == firstDesc.signature)

                // Check that there were no errors or warnings.
                results.checkNoDiagnostics()

                // Check that the delegate was passed build started and build ended events in the right place.
                results.checkCapstoneEvents()


                // Make sure there were only 2 configured targets deserialized among all the tasks, and that all of the configured targets in the build request are contained in the deserialized description.
                var targets = Set<ConfiguredTarget>()
                var targetRefs = Set<Ref<ConfiguredTarget>>()
                for task in secondDesc.tasks {
                    if let target = task.forTarget, !task.isGate {
                        targets.insert(target)
                        targetRefs.insert(Ref(target))
                    }
                }
                // This check uses Refs because it is verifying that only 2 discrete objects were deserialized.
                #expect(targetRefs.count == 2)

                return secondDesc
            }

            // Blow away the build manifest file and rebuild.
            try localFS.remove(secondDesc.manifestPath)
            try await tester.checkBuild(runDestination: .macOS) { results in
                // Check that we got the BuildDescription in the expected way.
                #expect(results.buildDescriptionInfo.source == .new)

                // Check that there were no errors or warnings.
                results.checkNoDiagnostics()
            }
        }
    }
}

