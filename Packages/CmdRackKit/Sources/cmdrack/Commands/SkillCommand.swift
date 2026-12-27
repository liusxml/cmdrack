import ArgumentParser
import Foundation
import RackCore

struct SkillCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "skill",
        abstract: "Export Coding Agent SKILL.md rules.",
        subcommands: [Export.self]
    )

    struct Export: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "export",
            abstract: "Write SKILL.md to stdout (or --output path)."
        )

        @Option(name: .long, help: "Optional output file path.")
        var output: String?

        func run() async throws {
            let correlationID = UUID()
            do {
                let paths = ReadOnlyRuntimeContext.resolveAppPaths()
                let adapter = AIClientConfigAdapter(paths: paths)
                let content = adapter.exportSkillMarkdown()
                let payload = Data(content.utf8)

                if let outputPath = output {
                    let trimmed = outputPath.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else {
                        throw CLIValidationFailure(
                            code: "invalid_arguments",
                            message: "Output path must not be empty.",
                            recovery: "Provide a valid file path for --output or omit it to write to stdout."
                        )
                    }
                    let outputURL = URL(fileURLWithPath: trimmed).standardizedFileURL
                    let status = UnsafeDarwinBridge.inspectPath(outputURL.path)
                    if status.exists && status.isSymlink {
                        let destination =
                            (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: outputURL.path)) ?? ""
                        throw RackError.configSymlinkDetected(path: outputURL.path, target: destination)
                    }
                    let parentDir = outputURL.deletingLastPathComponent()
                    do {
                        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
                    } catch {
                        throw RackError.ioError(path: parentDir.path, detail: error.localizedDescription)
                    }
                    try UnsafeDarwinBridge.createSecureFileAtomically(
                        atPath: outputURL.path,
                        permissions: 0o600,
                        contents: payload
                    )
                } else {
                    CLIOutputWriter.writeStandardOutput(payload)
                }
            } catch let error as RackError {
                throw CLIOutputWriter.emitRackError(error, json: false, correlationID: correlationID)
            } catch let validation as CLIValidationFailure {
                throw CLIOutputWriter.emitFailure(
                    code: validation.code,
                    message: validation.message,
                    recovery: validation.recovery,
                    exitCode: validation.exitCode,
                    json: false,
                    correlationID: correlationID
                )
            }
        }
    }
}
