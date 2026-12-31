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

enum Git {
    static func displayURL(_ url: String) -> String {
        guard url.contains("://") else { return url }
        guard var components = URLComponents(string: url), components.scheme != nil else { return "<redacted URL>" }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        return components.string ?? "<redacted URL>"
    }

    static func checkout(url: String, revision: String, into directory: URL, submodules: Bool, log: URL?) async throws -> String {
        try FileManager.default.makeDirectory(directory.deletingLastPathComponent())
        try await Command(arguments: ["git", "clone", "--no-checkout", "--", url, directory.path], environment: nonInteractive).checked(log: log)

        var resolved: String?
        for candidate in ["origin/\(revision)", revision] where resolved == nil {
            resolved = await resolveCommit(candidate, in: directory)
        }
        guard let commit = resolved else {
            throw SpecError(description: "unable to resolve revision '\(revision)' in \(displayURL(url))")
        }

        try await git(directory, "checkout", "--detach", commit).checked(log: log)
        if submodules {
            try await git(directory, "submodule", "update", "--init", "--recursive").checked(log: log)
        }
        return commit
    }

    static func resolveCommit(_ revision: String, in directory: URL) async -> String? {
        try? await git(directory, "rev-parse", "--verify", "--quiet", "\(revision)^{commit}").capture()
    }

    static func describe(_ directory: URL) async -> (revision: String, dirty: Bool)? {
        guard let revision = try? await git(directory, "rev-parse", "HEAD").capture(),
              let status = try? await git(directory, "status", "--porcelain", "--untracked-files=normal").capture() else {
            return nil
        }
        return (revision, !status.isEmpty)
    }

    private static let nonInteractive = ["GIT_TERMINAL_PROMPT": "0"]

    private static func git(_ directory: URL, _ arguments: String...) -> Command {
        Command(arguments: ["git", "-C", directory.path] + arguments, environment: nonInteractive)
    }
}
