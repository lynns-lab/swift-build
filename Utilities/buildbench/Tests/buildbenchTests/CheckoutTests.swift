//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift open source project
//
// Copyright (c) 2026 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See http://swift.org/LICENSE.txt for license information
// See http://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

import Foundation
import Testing
@testable import buildbench

@Test func checkoutDescriptionOmitsCredentials() {
    let command = Command(arguments: ["git", "clone", "https://user:pass@example.com/path.git?token=value"])
    #expect(command.displayString == "git clone https://example.com/path.git")
}

@Test func commandFailureReportsLogLocationWithoutCopyingProcessOutput() throws {
    let log = FileManager.default.temporaryDirectory.appending(UUID().uuidString)
    try "private diagnostic".write(to: log, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: log) }
    let failure = CommandFailure(command: Command(arguments: ["swift", "build"]), status: .exited(1), log: log)
    #expect(failure.description.contains(log.path))
    #expect(!failure.description.contains("private diagnostic"))
}

@Test func failedCheckoutPreservesExistingScratchFiles() async throws {
    let fs = FileManager.default
    let scratch = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let builder = ToolBuilder(swiftBuildPath: scratch, workDirectory: scratch, verbose: false)
    let existing = builder.swiftPMCheckout.appendingPathComponent("notes.txt")
    try fs.createDirectory(at: existing.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? fs.removeItem(at: scratch) }
    try "unsaved".write(to: existing, atomically: true, encoding: .utf8)

    await #expect(throws: CommandFailure.self) {
        try await builder.buildSwiftPM(url: scratch.appendingPathComponent("missing").path, revision: "main")
    }
    #expect(try String(contentsOf: existing, encoding: .utf8) == "unsaved")
}

@Test func localDependenciesKeepSeparateSwiftBuildCheckouts() throws {
    let fs = FileManager.default
    let root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let scratch = root.appending("scratch")
    let candidate = root.appending("swift-build")
    let baseline = scratch.appending("baseline/swift-build")
    let driver = root.appending("swift-driver")
    defer { try? fs.removeItem(at: root) }
    for package in [candidate, baseline, driver, root.appending("swiftpm")] {
        try fs.makeDirectory(package)
        try "".write(to: package.appending("Package.swift"), atomically: true, encoding: .utf8)
    }

    for builder in [
        ToolBuilder(swiftBuildPath: candidate, workDirectory: scratch, verbose: false, useLocalDependencies: true),
        ToolBuilder(swiftBuildPath: baseline, workDirectory: scratch, side: "baseline", verbose: false, useLocalDependencies: true),
    ] {
        try builder.prepareLocalDependencies(candidate: candidate)
        let siblings = builder.swiftPMCheckout.deletingLastPathComponent()
        #expect(siblings.appending("swift-build").resolvingSymlinksInPath().path == builder.swiftBuildPath.resolvingSymlinksInPath().path)
        #expect(siblings.appending("swift-driver").resolvingSymlinksInPath().path == driver.resolvingSymlinksInPath().path)
        #expect(!fs.exists(builder.swiftPMCheckout))
    }
}
