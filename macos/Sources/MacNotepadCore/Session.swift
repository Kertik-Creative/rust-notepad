import Foundation

public struct SavedTab: Codable, Equatable, Sendable {
    public var path: String?
    public var title: String
    public var draftContent: String?
    public var cursorOffset: Int
    public var scrollLine: Int

    public init(
        path: String? = nil,
        title: String = "Untitled",
        draftContent: String? = nil,
        cursorOffset: Int = 0,
        scrollLine: Int = 0
    ) {
        self.path = path
        self.title = title
        self.draftContent = draftContent
        self.cursorOffset = cursorOffset
        self.scrollLine = scrollLine
    }
}

public struct NotepadSession: Codable, Equatable, Sendable {
    public var tabs: [SavedTab]
    public var activeTab: Int
    public var wordWrap: Bool
    public var zoom: Double

    public init(
        tabs: [SavedTab] = [],
        activeTab: Int = 0,
        wordWrap: Bool = false,
        zoom: Double = 1.0
    ) {
        self.tabs = tabs
        self.activeTab = activeTab
        self.wordWrap = wordWrap
        self.zoom = zoom
    }

    public static func defaultPath() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("MacNotepad", isDirectory: true)
            .appendingPathComponent("session.json")
    }

    public static func load(from url: URL = defaultPath()) -> NotepadSession {
        guard let data = try? Data(contentsOf: url),
              let session = try? JSONDecoder().decode(NotepadSession.self, from: data) else {
            return NotepadSession()
        }
        return session
    }

    public func save(to url: URL = defaultPath()) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        let tmp = url.appendingPathExtension("tmp")
        try data.write(to: tmp, options: .atomic)
        _ = try? FileManager.default.replaceItemAt(url, withItemAt: tmp)
    }
}
