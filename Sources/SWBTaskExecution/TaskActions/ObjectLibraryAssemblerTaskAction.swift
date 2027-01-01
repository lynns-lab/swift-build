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
        @Argument var inputs: [Path]
        @Option var output: Path
        @Option var linkerResponseFileFormat: ResponseFileFormat
        @Option var slice: [String] = []
        @Option var inputCount: [Int] = []

        func validate() throws {
            guard !slice.isEmpty || !inputCount.isEmpty else { return }
            guard slice.count == inputCount.count, Set(slice).count == slice.count,
                  slice.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && Path($0).basename == $0 }) else {
                throw ValidationError("Expected one input count per distinct slice directory.")
            }
            var remaining = inputs.count
            for count in inputCount {
                guard count > 0 && count <= remaining else { throw ValidationError("Invalid slice input count.") }
                remaining -= count
            }
            guard remaining == 0 else { throw ValidationError("Expected a slice for every input.") }
        }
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
            let fs = executionDelegate.fs
            if fs.isDirectory(options.output) {
                try fs.removeDirectory(options.output)
            } else if fs.exists(options.output) || fs.isSymlink(options.output) {
                try fs.remove(options.output)
            }
            var inputs = options.inputs[...]
            if options.slice.isEmpty {
                try assemble(inputs, at: options.output, format: options.linkerResponseFileFormat, fs: fs)
            }
            for (name, count) in zip(options.slice, options.inputCount) {
                try assemble(inputs.prefix(count), at: options.output.join(name), format: options.linkerResponseFileFormat, fs: fs)
                inputs = inputs.dropFirst(count)
            }
            return .succeeded
        } catch {
            outputDelegate.emitError("\(error)")
            return .failed
        }
    }

    private func assemble(_ inputs: ArraySlice<Path>, at output: Path, format: ResponseFileFormat, fs: any FSProxy) throws {
        try fs.createDirectory(output, recursive: true)

        // Reserve generated names too. Later duplicates can resume at the first untried suffix.
        var nextSuffixByName: [String: Int] = [:]
        var inputsWithDestinations: [(source: Path, destination: String)] = []

        // Process each input to determine its destination name
        for input in inputs {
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
            let destinationPath = output.join(item.destination)
            try fs.copy(item.source, to: destinationPath)
        }

        // Build args array with flattened paths
        let args = inputsWithDestinations.map { item in
            output.join(item.destination).strWithPosixSlashes
        }

        try fs.write(output.join("args.resp"), contents: ByteString(encodingAsUTF8: ResponseFiles.responseFileContents(args: args, format: format)))
    }
}
