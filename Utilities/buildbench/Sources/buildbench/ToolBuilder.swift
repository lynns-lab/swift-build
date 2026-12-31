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

struct BuiltTools {
    var buildServiceBundle: URL?
    var swiftpmBinDirectory: URL?
}

struct ToolBuilder {
    var swiftBuildPath: URL
    var workDirectory: URL
    var side: String? = nil
    var verbose: Bool
    var useLocalDependencies = ProcessInfo.processInfo.environment["SWIFTCI_USE_LOCAL_DEPS"] != nil

    private var logDirectory: URL { workDirectory.appending("logs") }
    private var packageDirectory: URL { workDirectory.appending(side ?? "candidate") }
    var swiftPMCheckout: URL { packageDirectory.appending("swiftpm") }

    private func log(_ name: String) -> URL? {
        verbose ? nil : logDirectory.appending("\(name)\(side.map { "-\($0)" } ?? "").log")
    }

    private var label: String { side.map { " (\($0))" } ?? "" }

    func prepareLocalDependencies(candidate: URL) throws {
        guard useLocalDependencies else { return }
        let fs = FileManager.default
        try fs.makeDirectory(packageDirectory)
        // Local SwiftPM manifests look for ../swift-build. A revision clone is already
        // there but needs the same sibling packages as the candidate checkout.
        let localBuild = packageDirectory.appending("swift-build")
        let isRevision = swiftBuildPath.path == localBuild.path
        if !isRevision {
            try fs.createSymbolicLink(at: localBuild, withDestinationURL: swiftBuildPath)
        }
        let root = (isRevision ? candidate : swiftBuildPath).deletingLastPathComponent()
        for package in try fs.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
            let name = package.lastPathComponent
            guard !["swift-build", "swiftpm"].contains(name.lowercased()), fs.exists(package.appending("Package.swift")) else { continue }
            try fs.createSymbolicLink(at: packageDirectory.appending(name), withDestinationURL: package)
        }
    }

    func buildSwiftBuild() async throws -> URL {
        try FileManager.default.makeDirectory(logDirectory)
        print("==> Building swift-build\(label) (release) from \(swiftBuildPath.path)")
        let base = ["swift", "build", "-c", "release", "--package-path", swiftBuildPath.path]
        try await Command(arguments: base + ["--product", "SWBBuildServiceBundle"]).checked(log: log("build-swift-build"))
        let binPath = try await Command(arguments: base + ["--show-bin-path"]).capture()
        let bundle = URL(fileURLWithPath: binPath).appending("SWBBuildServiceBundle")
        guard FileManager.default.exists(bundle) else {
            throw SpecError(description: "expected build service at \(bundle.path) but it does not exist")
        }
        print("    \(bundle.path)")
        return bundle
    }

    func buildSwiftPM(url: String, revision: String) async throws -> (binDirectory: URL, revision: String) {
        try FileManager.default.makeDirectory(logDirectory)
        let checkout = swiftPMCheckout
        print("==> Checking out SwiftPM\(label) \(revision) from \(Git.displayURL(url))")
        let commit = try await Git.checkout(url: url, revision: revision, into: checkout, submodules: false, log: log("checkout-swiftpm"))
        print("    \(commit)")

        print("==> Pointing SwiftPM\(label)'s swift-build dependency at \(swiftBuildPath.path)")
        if !useLocalDependencies {
            let package = ["swift", "package", "--package-path", checkout.path]
            try await Command(arguments: package + ["edit", "swift-build", "--path", swiftBuildPath.path]).checked(log: log("edit-swift-build"))
        }

        print("==> Building SwiftPM\(label) (release)")
        let base = ["swift", "build", "-c", "release", "--package-path", checkout.path]
        do {
            try await Command(arguments: base).checked(log: log("build-swiftpm"))
        }
        let binDirectory = URL(fileURLWithPath: try await Command(arguments: base + ["--show-bin-path"]).capture())
        guard FileManager.default.exists(binDirectory.appending("swift-build")) else {
            throw SpecError(description: "expected SwiftPM at \(binDirectory.appending("swift-build").path) but it does not exist")
        }
        print("    \(binDirectory.appending("swift-build").path)")
        return (binDirectory, commit)
    }
}
