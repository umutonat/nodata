import Foundation
import Testing

struct CrashTests {
    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["NODATA_CRASH_TEST"] != nil),
        arguments: ["json", "protobuf"]
    )
    func killedWriterNeverLosesAcknowledgedWrites(_ engine: String) throws {
        let rounds = Int(ProcessInfo.processInfo.environment["NODATA_CRASH_TEST"] ?? "") ?? 25
        let writer = try writerExecutable()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("store").path
        let acknowledgements = directory.appendingPathComponent("acks").path

        for round in 0 ..< rounds {
            let process = try launch(writer, ["write", engine, database, acknowledgements])
            usleep(UInt32.random(in: 150_000 ... 600_000))
            guard process.isRunning else {
                Issue.record("round \(round): writer exited early: \(output(of: process))")
                return
            }
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
            #expect(process.terminationReason == .uncaughtSignal)

            let verifier = try launch(writer, ["verify", engine, database, acknowledgements])
            verifier.waitUntilExit()
            let report = output(of: verifier)
            guard verifier.terminationStatus == 0 else {
                Issue.record("round \(round): \(report)")
                return
            }
            print("\(engine) round \(round): \(report)", terminator: "")
        }
    }

    private func launch(_ executable: URL, _ arguments: [String]) throws -> Process {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        return process
    }

    private func output(of process: Process) -> String {
        guard let pipe = process.standardOutput as? Pipe else { return "" }
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    /// The writer is a separate executable so its stored type name never matches the test bundle's.
    private func writerExecutable() throws -> URL {
        var information = Dl_info()
        try #require(dladdr(#dsohandle, &information) != 0 && information.dli_fname != nil)
        var products = URL(fileURLWithPath: String(cString: information.dli_fname))
        while products.pathComponents.count > 1, products.pathExtension != "xctest" {
            products.deleteLastPathComponent()
        }
        let writer = products.deletingLastPathComponent().appendingPathComponent("NoDataCrashWriter")
        try #require(
            FileManager.default.isExecutableFile(atPath: writer.path),
            "Build it first: swift build --product NoDataCrashWriter"
        )
        return writer
    }
}
