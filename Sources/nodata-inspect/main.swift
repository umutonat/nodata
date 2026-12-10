import Foundation
import NoData

let arguments = CommandLine.arguments.dropFirst()
guard !arguments.isEmpty, !arguments.contains("-h"), !arguments.contains("--help") else {
    print("usage: nodata-inspect <database file>...")
    print("Prints a read-only summary of NoData JSON or protobuf journals without opening them for writing.")
    exit(arguments.isEmpty ? 64 : 0)
}

var failed = false
for path in arguments {
    do {
        let report = try NoDataInspection.inspect(URL(fileURLWithPath: path))
        print("""
        \(path)
          engine:              \(report.engine == .json ? "json" : "protobuf")
          type:                \(report.typeName.isEmpty ? "(empty)" : report.typeName)
          encrypted:           \(report.isEncrypted ? "yes" : "no")
          size:                \(report.fileSize) bytes
          records:             \(report.recordCount)
          live documents:      \(report.liveDocuments)
          deleted documents:   \(report.deletedDocuments)
          latest revision:     \(report.latestRevision)
          compacted through:   \(report.compactedThrough)
          incomplete tail:     \(report.incompleteTailBytes) bytes
        """)
    } catch {
        failed = true
        FileHandle.standardError.write(Data("\(path): \(error.localizedDescription)\n".utf8))
    }
}

exit(failed ? 1 : 0)
