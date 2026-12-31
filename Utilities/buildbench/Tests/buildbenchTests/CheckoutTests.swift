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

@Test func failedCheckoutPreservesExistingScratchFiles() async throws {
    let fs = FileManager.default
    let scratch = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let existing = scratch.appendingPathComponent("swiftpm/notes.txt")
    try fs.createDirectory(at: existing.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? fs.removeItem(at: scratch) }
    try "unsaved".write(to: existing, atomically: true, encoding: .utf8)

    let builder = ToolBuilder(swiftBuildPath: scratch, workDirectory: scratch, verbose: false)
    await #expect(throws: CommandFailure.self) {
        try await builder.buildSwiftPM(url: scratch.appendingPathComponent("missing").path, revision: "main")
    }
    #expect(try String(contentsOf: existing, encoding: .utf8) == "unsaved")
}
