import Foundation

/// The app's own folders in the user's Library, under its name — Simbia Vision. What an earlier build kept under the
/// old name (Simbia Captions) is moved over the first time, and the old name stays as a link to it, so a copy of the
/// app or of `simbia` from before still finds its files.
public enum AppData {
    /// ~/Library/Application Support/Simbia Vision
    public static let support: URL = folder(in: .applicationSupportDirectory, before: ["Simbia Captions"], link: true)
    /// ~/Library/Caches/Simbia Vision
    public static let caches: URL = folder(in: .cachesDirectory, before: ["SimbiaCaptions", "Simbia Captions"], link: false)

    private static func folder(in place: FileManager.SearchPathDirectory, before: [String], link: Bool) -> URL {
        let fm = FileManager.default
        let base = fm.urls(for: place, in: .userDomainMask)[0]
        let now = base.appending(path: "Simbia Vision", directoryHint: .isDirectory)
        if !fm.fileExists(atPath: now.path) {
            for name in before {
                let old = base.appending(path: name, directoryHint: .isDirectory)
                // a real folder (not the link an earlier move left)
                guard (try? old.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false,
                      (try? fm.moveItem(at: old, to: now)) != nil else { continue }
                if link { try? fm.createSymbolicLink(at: old, withDestinationURL: now) }
                break
            }
        }
        try? fm.createDirectory(at: now, withIntermediateDirectories: true)
        return now
    }
}
