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

public import SWBCore
import SWBUtil
import ArgumentParser

public final class ObjectLibraryAssemblerTaskAction: TaskAction {
    public override class var toolIdentifier: String {
        return "assemble-object-library"
    }

    private struct Options: ParsableArguments {
        @Argument var inputs: [String]
        @Option var output: Path
        @Option var linkerResponseFileFormat: ResponseFileFormat
    }

    override public func performTaskAction(
        _ task: any ExecutableTask,
        dynamicExecutionDelegate: any DynamicTaskExecutionDelegate,
        executionDelegate: any TaskExecutionDelegate,
        clientDelegate: any TaskExecutionClientDelegate,
        outputDelegate: any TaskOutputDelegate
    ) async -> CommandResult {
        do {
            let options = try Options.parse(Array(task.commandLineAsStrings.dropFirst()))
            let inputs = try ResponseFiles.expandResponseFiles(options.inputs, fileSystem: executionDelegate.fs, relativeTo: task.workingDirectory, format: options.linkerResponseFileFormat)
            try? executionDelegate.fs.remove(options.output)
            try executionDelegate.fs.createDirectory(options.output, recursive: true)

            // Reserve generated names too. Later duplicates can resume at the first untried suffix.
            var nextSuffixByName: [String: Int] = [:]
            var inputsWithDestinations: [(source: Path, destination: String)] = []

            for argument in inputs {
                let input = Path(argument)
                // Always use lowercase basenames to avoid collisions on case-insensitive filesystems
                let basename = Path(input.basename.lowercased())
                var destinationName = basename.str
                if var count = nextSuffixByName[destinationName] {
                    let nameWithoutSuffix = basename.basenameWithoutSuffix
                    let suffix = basename.fileSuffix  // Includes the dot
                    repeat {
                        destinationName = "\(nameWithoutSuffix)-\(count)\(suffix)"
                        count += 1
                    } while nextSuffixByName[destinationName] != nil
                    nextSuffixByName[basename.str] = count
                }

                nextSuffixByName[destinationName] = 1
                inputsWithDestinations.append((source: input, destination: destinationName))
            }

            // Copy files with their resolved destination names
            for item in inputsWithDestinations {
                let destinationPath = options.output.join(item.destination)
                try executionDelegate.fs.copy(item.source, to: destinationPath)
            }

            // Build args array with flattened paths
            let args = inputsWithDestinations.map { item in
                options.output.join(item.destination).strWithPosixSlashes
            }

            try executionDelegate.fs.write(options.output.join("args.resp"), contents: ByteString(encodingAsUTF8: ResponseFiles.responseFileContents(args: args, format: options.linkerResponseFileFormat)))
            return .succeeded
        } catch {
            outputDelegate.emitError("\(error)")
            return .failed
        }
    }
}
