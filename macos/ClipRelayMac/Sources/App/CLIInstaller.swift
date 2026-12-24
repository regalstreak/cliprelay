// Installs the bundled `cliprelay` command-line tool by symlinking it onto the PATH.

import Foundation

enum CLIInstaller {
    static var bundledToolPath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/cliprelay").path
    }

    /// Candidate bin directories, most preferred first. Only user-writable ones are used.
    static var candidateDirectories: [String] {
        ["/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.local/bin"]
    }

    /// Directory where a `cliprelay` link to this app's tool already exists, if any.
    static func installedLocation() -> String? {
        let target = (bundledToolPath as NSString).resolvingSymlinksInPath
        for dir in candidateDirectories {
            let link = dir + "/cliprelay"
            if (link as NSString).resolvingSymlinksInPath == target,
               FileManager.default.fileExists(atPath: link) {
                return dir
            }
        }
        return nil
    }

    enum InstallError: Error, LocalizedError {
        case toolMissing
        case noWritableDirectory
        var errorDescription: String? {
            switch self {
            case .toolMissing: return "This build of ClipRelay does not include the command-line tool."
            case .noWritableDirectory: return "None of \(CLIInstaller.candidateDirectories.joined(separator: ", ")) is writable."
            }
        }
    }

    @discardableResult
    static func install() throws -> URL {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: bundledToolPath) else { throw InstallError.toolMissing }
        for dir in candidateDirectories {
            if dir.hasPrefix(NSHomeDirectory()) {
                try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            }
            guard fm.isWritableFile(atPath: dir) else { continue }
            let link = URL(fileURLWithPath: dir).appendingPathComponent("cliprelay")
            // Replace an older link (e.g. to an app moved elsewhere), never a real file.
            if let dest = try? fm.destinationOfSymbolicLink(atPath: link.path) {
                if dest == bundledToolPath { return link }
                try fm.removeItem(at: link)
            } else if fm.fileExists(atPath: link.path) {
                continue
            }
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: bundledToolPath)
            return link
        }
        throw InstallError.noWritableDirectory
    }
}
