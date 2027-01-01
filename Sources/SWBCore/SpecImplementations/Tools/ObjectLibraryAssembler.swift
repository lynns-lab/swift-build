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

import SWBMacro
import SWBUtil

public final class ObjectLibraryAssemblerSpec : GenericLinkerSpec, SpecIdentifierType, @unchecked Sendable {
    public static let identifier: String = "org.swift.linkers.object-library-assembler"

    /// A single task owns the whole product so that changing the slice set replaces
    /// the old directory and install tasks can depend on its creation.
    package func constructMultiSliceTask(_ cbc: CommandBuildContext, _ delegate: any TaskGenerationDelegate, slices: [(name: String, inputCount: Int)]) async {
        let arguments = slices.flatMap { ["--slice", $0.name, "--input-count", String($0.inputCount)] }
        let commandLine = await commandLineFromTemplate(cbc, delegate, optionContext: discoveredCommandLineToolSpecInfo(cbc.producer, cbc.scope, delegate), specialArgs: arguments)
        let outputs = [cbc.output] + slices.map { cbc.output.join($0.name) }
        let ruleInfo = ["AssembleObjectLibrary", cbc.output.str, cbc.scope.evaluate(BuiltinMacros.CURRENT_VARIANT), slices.map(\.name).joined(separator: " ")]
        delegate.createTask(type: self, ruleInfo: ruleInfo, commandLine: commandLine.map(\.asString), environment: environmentFromSpec(cbc, delegate), workingDirectory: cbc.producer.defaultWorkingDirectory, inputs: cbc.inputs.map { delegate.createNode($0.absolutePath) } + cbc.commandOrderingInputs, outputs: outputs.map { delegate.createNode($0) } + cbc.commandOrderingOutputs, action: createTaskAction(cbc, delegate), execDescription: resolveExecutionDescription(cbc, delegate), enableSandboxing: enableSandboxing)
    }

    public override func createTaskAction(_ cbc: CommandBuildContext, _ delegate: any TaskGenerationDelegate) -> (any PlannedTaskAction)? {
        return delegate.taskActionCreationDelegate.createObjectLibraryAssemblerTaskAction()
    }
}
