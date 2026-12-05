import Foundation

/// 首次启动时把 app 自带命令行链接到 ~/.local/bin/sweep，供 agent 运行 `sweep keep`。
public enum CommandLineLink {
    public enum Outcome: Equatable {
        case created, updated, alreadyLinked, keptExistingFile, keptForeignLink, failed(String)
    }

    public static func install(target: URL, at link: URL) -> Outcome {
        let fm = FileManager.default
        switch FileKind.of(link) {
        case nil:
            do {
                try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.createSymbolicLink(at: link, withDestinationURL: target)
                return .created
            } catch {
                return .failed(error.localizedDescription)
            }
        case .symlink:
            let current = (try? fm.destinationOfSymbolicLink(atPath: link.path)) ?? ""
            if current == target.path { return .alreadyLinked }
            guard current.hasSuffix("/Sweep.app/Contents/Helpers/sweep") else { return .keptForeignLink }
            do {
                try fm.removeItem(at: link)
                try fm.createSymbolicLink(at: link, withDestinationURL: target)
                return .updated
            } catch {
                return .failed(error.localizedDescription)
            }
        default:
            return .keptExistingFile
        }
    }
}
