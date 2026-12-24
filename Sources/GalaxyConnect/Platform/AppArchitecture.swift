import Darwin

/// Which slice of the universal app is running: Apple Silicon, Intel, or Intel translated by
/// Rosetta on an Apple Silicon Mac (the user ticked "Open using Rosetta" in Finder).
enum AppArchitecture {
    case appleSilicon
    case intel
    case rosetta

    static let current: AppArchitecture = {
        #if arch(arm64)
        return .appleSilicon
        #else
        // 1 when this process is translated; the key is missing on Intel Macs.
        var translated: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let found = sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0
        return found && translated == 1 ? .rosetta : .intel
        #endif
    }()

    /// For a bug report.
    var reportName: String {
        switch self {
        case .appleSilicon: "Apple Silicon (arm64)"
        case .intel: "Intel (x86_64)"
        case .rosetta: "Intel (x86_64) with Rosetta"
        }
    }

    /// For the log: the slice and how it runs.
    var logName: String {
        switch self {
        case .appleSilicon: "arm64"
        case .intel: "x86_64"
        case .rosetta: "x86_64 (Rosetta)"
        }
    }
}
