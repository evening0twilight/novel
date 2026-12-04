import AppKit
import SwiftUI

// MARK: - Data Models

enum DocCategory: String, CaseIterable, Identifiable {
    case chapter = "正文"
    case outline = "设定与大纲"
    case archived = "定稿归档"

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .chapter: return "doc.text"
        case .outline: return "list.bullet.rectangle"
        case .archived: return "checkmark.seal"
        }
    }
}

struct ManuscriptDoc: Identifiable, Hashable {
    let id: String          // relative path from desk.root
    let url: URL
    let book: String
    let title: String
    let category: DocCategory
    let modified: Date
}

struct BookShelfGroup: Identifiable {
    let id: String          // book name
    let name: String
    let chapters: [ManuscriptDoc]
    let outlines: [ManuscriptDoc]
    let archived: [ManuscriptDoc]

    var allDocs: [ManuscriptDoc] { chapters + outlines + archived }
}

struct ReviewReplyDoc: Identifiable, Hashable {
    let id: String
    let url: URL
    let book: String
    let title: String
    let kindLabel: String
    let modified: Date
}

enum AnnotationTag: String, CaseIterable, Identifiable, Codable {
    case style = "文风/AI味"
    case logic = "逻辑/连续性"
    case typo = "错别字/病句"
    case idea = "待改/灵感"

    var id: String { rawValue }
    var color: Color {
        switch self {
        case .style: return .orange
        case .logic: return .red
        case .typo: return .blue
        case .idea: return .purple
        }
    }
}

struct ChapterAnnotation: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var relPath: String
    var quote: String
    var locationHint: Int
    var note: String
    var tag: AnnotationTag = .style
    var resolved: Bool = false
    var createdAt: Date = Date()
    var contextBefore: String? = nil
    var contextAfter: String? = nil
    var revisedTo: String? = nil
    var revisedLocationHint: Int? = nil
}

enum PaperTheme: String, CaseIterable, Identifiable {
    case ivory = "宣纸"
    case white = "素白"
    case sage = "护眼"
    case night = "夜间"

    var id: String { rawValue }

    var backgroundNS: NSColor {
        switch self {
        case .ivory: return NSColor(red: 0.985, green: 0.972, blue: 0.942, alpha: 1)
        case .white: return NSColor.textBackgroundColor
        case .sage:  return NSColor(red: 0.935, green: 0.962, blue: 0.938, alpha: 1)
        case .night: return NSColor(red: 0.125, green: 0.132, blue: 0.148, alpha: 1)
        }
    }

    var textNS: NSColor {
        switch self {
        case .ivory: return NSColor(red: 0.17, green: 0.15, blue: 0.13, alpha: 1)
        case .white: return NSColor.textColor
        case .sage:  return NSColor(red: 0.13, green: 0.18, blue: 0.15, alpha: 1)
        case .night: return NSColor(red: 0.87, green: 0.88, blue: 0.90, alpha: 1)
        }
    }

    var backgroundSwiftUI: Color { Color(nsColor: backgroundNS) }
    var textSwiftUI: Color { Color(nsColor: textNS) }
}

// MARK: - Diff Engine (Paragraph LCS + Inline Character Diff)

enum InlineSegmentKind { case same, removed, added }

struct InlineSegment: Identifiable {
    let id = UUID()
    let kind: InlineSegmentKind
    let text: String
}

enum DiffHunkKind {
    case unchanged(String)
    case deleted(oldLine: String, oldIndex: Int)
    case inserted(newLine: String, newIndex: Int)
    case modified(oldLine: String, newLine: String, oldIndex: Int, newIndex: Int, segments: [InlineSegment])
}

struct DiffHunk: Identifiable {
    let id = UUID()
    let kind: DiffHunkKind

    var isChange: Bool {
        if case .unchanged = kind { return false }
        return true
    }
}

struct DiffSummary {
    let hunks: [DiffHunk]
    let addedChars: Int
    let removedChars: Int
    let changeCount: Int
}

enum EditorialDiffEngine {
    static func compute(oldText: String, newText: String) -> DiffSummary {
        let oldLines = splitLines(oldText)
        let newLines = splitLines(newText)
        let rawOps = lcsDiff(oldLines, newLines)

        // Pair adjacent delete + insert blocks into .modified hunks when lengths align
        var hunks: [DiffHunk] = []
        var i = 0
        var addedChars = 0
        var removedChars = 0
        var changeCount = 0

        while i < rawOps.count {
            if case .equal(let line) = rawOps[i] {
                hunks.append(DiffHunk(kind: .unchanged(line)))
                i += 1
                continue
            }
            var dels: [(String, Int)] = []
            var ins: [(String, Int)] = []
            while i < rawOps.count {
                switch rawOps[i] {
                case .delete(let s, let idx): dels.append((s, idx)); i += 1
                case .insert(let s, let idx): ins.append((s, idx)); i += 1
                case .equal: break
                }
                if i < rawOps.count, case .equal = rawOps[i] { break }
            }
            let paired = min(dels.count, ins.count)
            for p in 0..<paired {
                let (oLine, oIdx) = dels[p]
                let (nLine, nIdx) = ins[p]
                let segs = inlineDiff(old: oLine, new: nLine)
                for seg in segs {
                    if seg.kind == .added { addedChars += nonSpaceCount(seg.text) }
                    if seg.kind == .removed { removedChars += nonSpaceCount(seg.text) }
                }
                changeCount += 1
                hunks.append(DiffHunk(kind: .modified(oldLine: oLine, newLine: nLine, oldIndex: oIdx, newIndex: nIdx, segments: segs)))
            }
            if dels.count > paired {
                for p in paired..<dels.count {
                    removedChars += nonSpaceCount(dels[p].0)
                    changeCount += 1
                    hunks.append(DiffHunk(kind: .deleted(oldLine: dels[p].0, oldIndex: dels[p].1)))
                }
            }
            if ins.count > paired {
                for p in paired..<ins.count {
                    addedChars += nonSpaceCount(ins[p].0)
                    changeCount += 1
                    hunks.append(DiffHunk(kind: .inserted(newLine: ins[p].0, newIndex: ins[p].1)))
                }
            }
        }
        return DiffSummary(hunks: hunks, addedChars: addedChars, removedChars: removedChars, changeCount: changeCount)
    }

    static func revertHunk(_ hunk: DiffHunk, in currentText: String) -> String {
        var lines = splitLines(currentText)
        switch hunk.kind {
        case .unchanged:
            return currentText
        case .modified(let oldLine, _, _, let newIndex, _):
            if newIndex >= 0 && newIndex < lines.count {
                lines[newIndex] = oldLine
            }
        case .inserted(_, let newIndex):
            if newIndex >= 0 && newIndex < lines.count {
                lines.remove(at: newIndex)
            }
        case .deleted(let oldLine, let oldIndex):
            let insertAt = min(max(0, oldIndex), lines.count)
            lines.insert(oldLine, at: insertAt)
        }
        return lines.joined(separator: "\n")
    }

    private enum LineOp {
        case equal(String)
        case delete(String, Int)
        case insert(String, Int)
    }

    private static func splitLines(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
    }

    private static func nonSpaceCount(_ s: String) -> Int {
        s.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.count
    }

    private static func lcsDiff(_ a: [String], _ b: [String]) -> [LineOp] {
        // Trim common prefix & suffix for speed
        var prefix = 0
        while prefix < a.count && prefix < b.count && a[prefix] == b[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < (a.count - prefix) && suffix < (b.count - prefix)
                && a[a.count - 1 - suffix] == b[b.count - 1 - suffix] { suffix += 1 }

        var ops: [LineOp] = []
        for idx in 0..<prefix { ops.append(.equal(a[idx])) }

        let aMid = Array(a[prefix..<(a.count - suffix)])
        let bMid = Array(b[prefix..<(b.count - suffix)])
        let m = aMid.count, n = bMid.count

        if m > 0 && n > 0 && m * n <= 250_000 {
            var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
            for i in stride(from: m - 1, through: 0, by: -1) {
                for j in stride(from: n - 1, through: 0, by: -1) {
                    if aMid[i] == bMid[j] {
                        dp[i][j] = dp[i + 1][j + 1] + 1
                    } else {
                        dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                    }
                }
            }
            var i = 0, j = 0
            while i < m && j < n {
                if aMid[i] == bMid[j] {
                    ops.append(.equal(aMid[i]))
                    i += 1; j += 1
                } else if dp[i + 1][j] >= dp[i][j + 1] {
                    ops.append(.delete(aMid[i], prefix + i))
                    i += 1
                } else {
                    ops.append(.insert(bMid[j], prefix + j))
                    j += 1
                }
            }
            while i < m { ops.append(.delete(aMid[i], prefix + i)); i += 1 }
            while j < n { ops.append(.insert(bMid[j], prefix + j)); j += 1 }
        } else {
            for i in 0..<m { ops.append(.delete(aMid[i], prefix + i)) }
            for j in 0..<n { ops.append(.insert(bMid[j], prefix + j)) }
        }

        for idx in (a.count - suffix)..<a.count { ops.append(.equal(a[idx])) }
        return ops
    }

    private static func inlineDiff(old: String, new: String) -> [InlineSegment] {
        let a = Array(old)
        let b = Array(new)
        var prefix = 0
        while prefix < a.count && prefix < b.count && a[prefix] == b[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < (a.count - prefix) && suffix < (b.count - prefix)
                && a[a.count - 1 - suffix] == b[b.count - 1 - suffix] { suffix += 1 }

        var raw: [(InlineSegmentKind, Character)] = []
        for idx in 0..<prefix { raw.append((.same, a[idx])) }

        let aMid = Array(a[prefix..<(a.count - suffix)])
        let bMid = Array(b[prefix..<(b.count - suffix)])
        let m = aMid.count, n = bMid.count

        if m == 0 {
            for ch in bMid { raw.append((.added, ch)) }
        } else if n == 0 {
            for ch in aMid { raw.append((.removed, ch)) }
        } else if m * n <= 160_000 {
            var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
            for i in stride(from: m - 1, through: 0, by: -1) {
                for j in stride(from: n - 1, through: 0, by: -1) {
                    if aMid[i] == bMid[j] {
                        dp[i][j] = dp[i + 1][j + 1] + 1
                    } else {
                        dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                    }
                }
            }
            var i = 0, j = 0
            while i < m && j < n {
                if aMid[i] == bMid[j] {
                    raw.append((.same, aMid[i]))
                    i += 1; j += 1
                } else if dp[i + 1][j] >= dp[i][j + 1] {
                    raw.append((.removed, aMid[i]))
                    i += 1
                } else {
                    raw.append((.added, bMid[j]))
                    j += 1
                }
            }
            while i < m { raw.append((.removed, aMid[i])); i += 1 }
            while j < n { raw.append((.added, bMid[j])); j += 1 }
        } else {
            for ch in aMid { raw.append((.removed, ch)) }
            for ch in bMid { raw.append((.added, ch)) }
        }

        for idx in (a.count - suffix)..<a.count { raw.append((.same, a[idx])) }

        // Merge consecutive characters of same kind
        var merged: [InlineSegment] = []
        for (kind, ch) in raw {
            if let last = merged.last, last.kind == kind {
                merged[merged.count - 1] = InlineSegment(kind: kind, text: last.text + String(ch))
            } else {
                merged.append(InlineSegment(kind: kind, text: String(ch)))
            }
        }
        return merged
    }
}

// MARK: - Editorial Store

@MainActor
final class EditorialStore: ObservableObject {
    @Published var books: [BookShelfGroup] = []
    @Published var activeDoc: ManuscriptDoc?
    @Published var draftText: String = ""
    @Published var savedText: String = ""
    @Published var sessionBaseline: String = ""
    @Published var annotations: [ChapterAnnotation] = []
    @Published var reviewReplies: [ReviewReplyDoc] = []
    @Published var authorReadPaths: Set<String> = []
    @Published var bookReviewFiles: [String: [String]] = [:]
    @Published var readingProgress: [String: Double] = [:]
    @Published var lastOpenedDocID: String? = nil
    @Published var selectedSelection: String = ""
    private var progressSaveWorkItem: DispatchWorkItem?
    @Published var selectedRange: NSRange = NSRange(location: 0, length: 0)
    @Published var focusRequest: (id: UUID, range: NSRange)?
    @Published var statusBanner: String = ""
    @Published var lastSavedAt: Date?

    // Pending switch guard
    @Published var pendingDocSwitch: ManuscriptDoc?

    // Editor typography preferences
    @Published var fontSize: Double = UserDefaults.standard.object(forKey: "edFontSize") as? Double ?? 17
    @Published var lineSpacing: Double = UserDefaults.standard.object(forKey: "edLineSpacing") as? Double ?? 10
    @Published var useSerif: Bool = UserDefaults.standard.object(forKey: "edUseSerif") as? Bool ?? true
    @Published var theme: PaperTheme = PaperTheme(rawValue: UserDefaults.standard.string(forKey: "edTheme") ?? "") ?? .ivory

    private var rootURL: URL?

    var hasUnsavedChanges: Bool { activeDoc != nil && draftText != savedText }
    var hasSessionChanges: Bool { activeDoc != nil && draftText != sessionBaseline }

    var activeAnnotations: [ChapterAnnotation] {
        guard let doc = activeDoc else { return [] }
        return annotations
            .filter { $0.relPath == doc.id }
            .sorted {
                if $0.resolved != $1.resolved { return !$0.resolved }
                return $0.locationHint < $1.locationHint
            }
    }

    var wordCount: Int {
        draftText.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.count
    }

    var paragraphCount: Int {
        draftText.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count
    }

    func unresolvedCount(for relPath: String) -> Int {
        annotations.filter { $0.relPath == relPath && !$0.resolved }.count
    }

    func saveTypographyPrefs() {
        UserDefaults.standard.set(fontSize, forKey: "edFontSize")
        UserDefaults.standard.set(lineSpacing, forKey: "edLineSpacing")
        UserDefaults.standard.set(useSerif, forKey: "edUseSerif")
        UserDefaults.standard.set(theme.rawValue, forKey: "edTheme")
    }

    func loadLibrary(root: URL) {
        self.rootURL = root
        loadAnnotations(root: root)
        loadChapterStatus(root: root)
        loadReadingProgress(root: root)
        rescan()
        if activeDoc == nil {
            let allDocs = books.flatMap { $0.allDocs }
            if let lastID = lastOpenedDocID, let match = allDocs.first(where: { $0.id == lastID }) {
                openImmediately(match)
            } else if let first = books.first?.chapters.first ?? allDocs.first {
                openImmediately(first)
            }
        } else if let current = activeDoc {
            loadReplies(forBook: current.book)
        }
    }

    func rescan() {
        guard let root = rootURL else { return }
        let fm = FileManager.default
        var bookNames = Set<String>()

        let materialsRoot = root.appendingPathComponent("资料")
        let archiveRoot = root.appendingPathComponent("定稿归档")

        for base in [materialsRoot, archiveRoot] {
            if let items = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                for item in items where (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    bookNames.insert(item.lastPathComponent)
                }
            }
        }

        let sortedBooks = bookNames.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        var groups: [BookShelfGroup] = []
        var reviewMap: [String: [String]] = [:]

        for book in sortedBooks {
            let bookMat = materialsRoot.appendingPathComponent(book)
            let chaptersDir = bookMat.appendingPathComponent("正文")
            let chapters = scanMarkdownFiles(in: chaptersDir, root: root, book: book, category: .chapter)
            let outlines = scanMarkdownFiles(in: bookMat, root: root, book: book, category: .outline)
            let archived = scanMarkdownFiles(in: archiveRoot.appendingPathComponent(book), root: root, book: book, category: .archived)
            if !chapters.isEmpty || !outlines.isEmpty || !archived.isEmpty {
                groups.append(BookShelfGroup(id: book, name: book, chapters: chapters, outlines: outlines, archived: archived))
            }
            let replyDir = root.appendingPathComponent("回信/审稿意见").appendingPathComponent(book)
            if let urls = try? fm.contentsOfDirectory(at: replyDir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
                reviewMap[book] = urls
                    .filter { ["md", "txt"].contains($0.pathExtension.lowercased()) }
                    .map { $0.lastPathComponent }
            }
        }
        self.books = groups
        self.bookReviewFiles = reviewMap
        if let book = activeDoc?.book {
            loadReplies(forBook: book)
        }
    }

    func isAuthorRead(_ doc: ManuscriptDoc) -> Bool {
        authorReadPaths.contains(doc.id)
    }

    func toggleAuthorRead(_ doc: ManuscriptDoc) {
        if authorReadPaths.contains(doc.id) {
            authorReadPaths.remove(doc.id)
            flashStatus("已取消「我已阅完」标记")
        } else {
            authorReadPaths.insert(doc.id)
            flashStatus("已标记「我已阅完」 ✓")
        }
        persistChapterStatus()
    }

    func aiReviewedModels(for doc: ManuscriptDoc) -> [String] {
        let files = bookReviewFiles[doc.book] ?? []
        guard !files.isEmpty else { return [] }
        let chapNum = extractSingleChapterNumber(from: doc.title)
        var models: [String] = []
        for filename in files {
            guard replyMatchesDoc(filename: filename, doc: doc, chapNum: chapNum) else { continue }
            let label = detectModelLabel(from: filename)
            if !models.contains(label) { models.append(label) }
        }
        return models
    }

    private func extractSingleChapterNumber(from title: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: #"第\s*0*(\d+)\s*章"#),
              let match = regex.firstMatch(in: title, range: NSRange(location: 0, length: (title as NSString).length)),
              match.numberOfRanges >= 2 else { return nil }
        let str = (title as NSString).substring(with: match.range(at: 1))
        return Int(str)
    }

    private func replyMatchesDoc(filename: String, doc: ManuscriptDoc, chapNum: Int?) -> Bool {
        if filename.hasPrefix(doc.title) { return true }
        if let num = chapNum {
            let ns = filename as NSString
            let full = NSRange(location: 0, length: ns.length)
            if let rangeRx = try? NSRegularExpression(pattern: #"第\s*0*(\d+)\s*[-~～至—]+\s*0*(\d+)\s*章"#) {
                for m in rangeRx.matches(in: filename, range: full) where m.numberOfRanges >= 3 {
                    if let s = Int(ns.substring(with: m.range(at: 1))),
                       let e = Int(ns.substring(with: m.range(at: 2))),
                       num >= s && num <= e { return true }
                }
            }
            if let singleRx = try? NSRegularExpression(pattern: #"第\s*0*(\d+)\s*章"#) {
                for m in singleRx.matches(in: filename, range: full) where m.numberOfRanges >= 2 {
                    if let n = Int(ns.substring(with: m.range(at: 1))), n == num { return true }
                }
            }
        } else if doc.category == .outline {
            if filename.contains("立项大纲") || filename.contains("总纲") || filename.contains(doc.title) {
                return true
            }
        }
        return false
    }

    private func detectModelLabel(from filename: String) -> String {
        let lower = filename.lowercased()
        if lower.contains("codex") || lower.contains("openai") || lower.contains("gpt") { return "GPT" }
        if lower.contains("deepseek") || lower.contains("harness") { return "DeepSeek" }
        if lower.contains("qwen") { return "Qwen" }
        if lower.contains("glm") { return "GLM" }
        return "模型"
    }

    private func chapterStatusFile(root: URL) -> URL {
        root.appendingPathComponent(".书稿协作").appendingPathComponent("chapter_status.json")
    }

    private func loadChapterStatus(root: URL) {
        let file = chapterStatusFile(root: root)
        guard let data = try? Data(contentsOf: file),
              let decoded = try? JSONDecoder().decode([String].self, from: data) else {
            authorReadPaths = []
            return
        }
        authorReadPaths = Set(decoded)
    }

    private func persistChapterStatus() {
        guard let root = rootURL else { return }
        let file = chapterStatusFile(root: root)
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted]
            let data = try encoder.encode(Array(authorReadPaths).sorted())
            try data.write(to: file, options: .atomic)
        } catch {
            flashStatus("阅读状态保存失败：\(error.localizedDescription)")
        }
    }

    private struct ReadingProgressPayload: Codable {
        var lastDocID: String?
        var progress: [String: Double]
    }

    func progress(for relPath: String) -> Double {
        readingProgress[relPath] ?? 0.0
    }

    func updateReadingProgress(for relPath: String, ratio: Double) {
        let clamped = min(1.0, max(0.0, ratio))
        if abs((readingProgress[relPath] ?? 0.0) - clamped) < 0.004 { return }
        readingProgress[relPath] = clamped
        schedulePersistReadingProgress()
    }

    private func readingProgressFile(root: URL) -> URL {
        root.appendingPathComponent(".书稿协作").appendingPathComponent("reading_progress.json")
    }

    private func loadReadingProgress(root: URL) {
        let file = readingProgressFile(root: root)
        guard let data = try? Data(contentsOf: file),
              let payload = try? JSONDecoder().decode(ReadingProgressPayload.self, from: data) else {
            readingProgress = [:]
            lastOpenedDocID = nil
            return
        }
        readingProgress = payload.progress
        lastOpenedDocID = payload.lastDocID
    }

    private func schedulePersistReadingProgress() {
        progressSaveWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.persistReadingProgressNow()
        }
        progressSaveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: item)
    }

    private func persistReadingProgressNow() {
        guard let root = rootURL else { return }
        let file = readingProgressFile(root: root)
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let payload = ReadingProgressPayload(lastDocID: lastOpenedDocID, progress: readingProgress)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(payload)
            try data.write(to: file, options: .atomic)
        } catch {}
    }

    private func scanMarkdownFiles(in dir: URL, root: URL, book: String, category: DocCategory) -> [ManuscriptDoc] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let rootPath = root.standardizedFileURL.path + "/"
        var docs: [ManuscriptDoc] = []
        for url in urls {
            let ext = url.pathExtension.lowercased()
            guard ext == "md" || ext == "txt" else { continue }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
            let fullPath = url.standardizedFileURL.path
            let rel = fullPath.hasPrefix(rootPath) ? String(fullPath.dropFirst(rootPath.count)) : url.lastPathComponent
            let title = url.deletingPathExtension().lastPathComponent
            docs.append(ManuscriptDoc(id: rel, url: url, book: book, title: title, category: category, modified: mod))
        }
        return docs.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    func loadReplies(forBook book: String) {
        guard let root = rootURL else { reviewReplies = []; return }
        let fm = FileManager.default
        let sources: [(String, String)] = [
            ("回信/审稿意见", "审稿意见"),
            ("回信/人物与伏笔", "人物与伏笔")
        ]
        var found: [ReviewReplyDoc] = []
        for (sub, label) in sources {
            let dir = root.appendingPathComponent(sub).appendingPathComponent(book)
            guard let urls = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for url in urls where ["md", "txt"].contains(url.pathExtension.lowercased()) {
                let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
                let rawName = url.deletingPathExtension().lastPathComponent
                // Clean trailing hash suffixes like "·3ea6eb86...md.c23fc022"
                let cleanTitle = cleanReplyTitle(rawName)
                found.append(ReviewReplyDoc(id: url.path, url: url, book: book, title: cleanTitle, kindLabel: label, modified: mod))
            }
        }
        reviewReplies = found.sorted { $0.modified > $1.modified }
    }

    private func cleanReplyTitle(_ raw: String) -> String {
        var s = raw
        if let range = s.range(of: #"\.md\.[0-9a-f]{6,}$"#, options: .regularExpression) {
            s.removeSubrange(range)
        }
        if let range = s.range(of: #"·[0-9a-f]{12,}$"#, options: .regularExpression) {
            s.removeSubrange(range)
        }
        return s
    }

    func requestOpen(_ doc: ManuscriptDoc) {
        if doc.id == activeDoc?.id { return }
        if hasUnsavedChanges {
            pendingDocSwitch = doc
        } else {
            openImmediately(doc)
        }
    }

    func openImmediately(_ doc: ManuscriptDoc) {
        let content = (try? String(contentsOf: doc.url, encoding: .utf8)) ?? ""
        activeDoc = doc
        lastOpenedDocID = doc.id
        draftText = content
        savedText = content
        sessionBaseline = content
        selectedSelection = ""
        selectedRange = NSRange(location: 0, length: 0)
        lastSavedAt = nil
        statusBanner = ""
        loadReplies(forBook: doc.book)
        reconcileAnnotationsWithCurrentText(previousText: nil)
        persistReadingProgressNow()
    }

    @discardableResult
    func saveCurrent() -> Bool {
        guard let doc = activeDoc else { return false }
        let previous = savedText
        do {
            try draftText.write(to: doc.url, atomically: true, encoding: .utf8)
            savedText = draftText
            lastSavedAt = Date()
            let autoResolved = reconcileAnnotationsWithCurrentText(previousText: previous)
            if autoResolved > 0 {
                flashStatus("已保存回原稿，并自动识别 \(autoResolved) 条批注已修改 ✓")
            } else {
                flashStatus("已保存回原稿")
            }
            return true
        } catch {
            flashStatus("保存失败：\(error.localizedDescription)")
            return false
        }
    }

    func resetSessionBaseline() {
        sessionBaseline = draftText
        flashStatus("已将当前正文设为新的对比基线")
    }

    func revertAllToBaseline(useSaved: Bool) {
        draftText = useSaved ? savedText : sessionBaseline
        flashStatus(useSaved ? "已还原至上次保存版本" : "已还原至打开时版本")
    }

    func addAnnotation(quote: String, range: NSRange, note: String, tag: AnnotationTag) {
        guard let doc = activeDoc else { return }
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedQuote = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedNote.isEmpty, !trimmedQuote.isEmpty else { return }
        let ns = draftText as NSString
        let actualRange = findBestRange(of: trimmedQuote, near: range.location, in: draftText) ?? range
        let beforeStart = max(0, actualRange.location - 18)
        let beforeLen = max(0, actualRange.location - beforeStart)
        let afterStart = min(ns.length, actualRange.location + actualRange.length)
        let afterLen = min(18, max(0, ns.length - afterStart))
        let ctxBefore = beforeLen > 0 ? ns.substring(with: NSRange(location: beforeStart, length: beforeLen)) : nil
        let ctxAfter = afterLen > 0 ? ns.substring(with: NSRange(location: afterStart, length: afterLen)) : nil

        let item = ChapterAnnotation(
            relPath: doc.id,
            quote: trimmedQuote,
            locationHint: actualRange.location,
            note: trimmedNote,
            tag: tag,
            contextBefore: ctxBefore,
            contextAfter: ctxAfter
        )
        annotations.append(item)
        persistAnnotations()
        flashStatus("已添加批注")
    }

    func toggleResolved(_ item: ChapterAnnotation) {
        guard let idx = annotations.firstIndex(where: { $0.id == item.id }) else { return }
        annotations[idx].resolved.toggle()
        persistAnnotations()
    }

    func updateAnnotationNote(_ item: ChapterAnnotation, note: String, tag: AnnotationTag) {
        guard let idx = annotations.firstIndex(where: { $0.id == item.id }) else { return }
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        annotations[idx].note = trimmed
        annotations[idx].tag = tag
        persistAnnotations()
        flashStatus("已更新批注")
    }

    func deleteAnnotation(_ item: ChapterAnnotation) {
        annotations.removeAll { $0.id == item.id }
        persistAnnotations()
    }

    @discardableResult
    func reconcileAnnotationsWithCurrentText(previousText: String?) -> Int {
        guard let doc = activeDoc else { return 0 }
        var updatedCount = 0
        for idx in annotations.indices where annotations[idx].relPath == doc.id {
            let ann = annotations[idx]
            if findBestRange(of: ann.quote, near: ann.locationHint, in: draftText) != nil {
                continue
            }
            if ann.resolved, let rev = ann.revisedTo, !rev.isEmpty,
               findBestRange(of: rev, near: ann.revisedLocationHint ?? ann.locationHint, in: draftText) != nil {
                continue
            }
            if let detected = detectRevisedSnippet(for: ann, previousText: previousText, currentText: draftText) {
                annotations[idx].revisedTo = detected.text
                annotations[idx].revisedLocationHint = detected.location
                annotations[idx].resolved = true
                updatedCount += 1
            } else if !ann.resolved {
                annotations[idx].revisedTo = "（原句已删除或大幅改写）"
                annotations[idx].resolved = true
                updatedCount += 1
            }
        }
        if updatedCount > 0 {
            persistAnnotations()
        }
        return updatedCount
    }

    private func detectRevisedSnippet(for ann: ChapterAnnotation, previousText: String?, currentText: String) -> (text: String, location: Int)? {
        let ns = currentText as NSString
        guard ns.length > 0 else { return nil }

        // 1. Anchor-based exact replacement extraction (contextBefore ... contextAfter)
        let beforeAnchor = (ann.contextBefore ?? "").trimmingCharacters(in: .newlines)
        let afterAnchor = (ann.contextAfter ?? "").trimmingCharacters(in: .newlines)
        if beforeAnchor.count >= 3 && afterAnchor.count >= 3,
           let bRange = findBestRange(of: beforeAnchor, near: max(0, ann.locationHint - beforeAnchor.count), in: currentText),
           let aRange = findBestRange(of: afterAnchor, near: bRange.location + bRange.length + ann.quote.count, in: currentText),
           aRange.location >= bRange.location + bRange.length {
            let midStart = bRange.location + bRange.length
            let midLen = aRange.location - midStart
            if midLen > 0 && midLen <= max(260, ann.quote.count * 3) {
                let snippet = ns.substring(with: NSRange(location: midStart, length: midLen)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !snippet.isEmpty { return (snippet, midStart) }
            }
        }

        // 2. Diff-based paragraph match when we have previousText (e.g. saving local edits)
        if let prev = previousText {
            let diff = EditorialDiffEngine.compute(oldText: prev, newText: currentText)
            for hunk in diff.hunks {
                if case .modified(let oldLine, let newLine, _, _, _) = hunk.kind,
                   oldLine.contains(ann.quote) {
                    let trimmedNew = newLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedNew.isEmpty,
                       let r = findBestRange(of: trimmedNew, near: ann.locationHint, in: currentText) {
                        return (trimmedNew, r.location)
                    }
                }
            }
        }

        // 3. Fallback for legacy annotations / external edits: closest paragraph near locationHint with character overlap
        let paragraphs = currentText.components(separatedBy: "\n")
        var cursor = 0
        let quoteChars = Set(ann.quote.filter { !$0.isWhitespace && !$0.isPunctuation })
        var bestCandidate: (text: String, location: Int, score: Double)? = nil
        for para in paragraphs {
            let trimmed = para.trimmingCharacters(in: .whitespacesAndNewlines)
            let paraLen = (para as NSString).length
            if !trimmed.isEmpty && abs(cursor - ann.locationHint) <= 900 {
                let pChars = Set(trimmed.filter { !$0.isWhitespace && !$0.isPunctuation })
                let overlap = quoteChars.isEmpty ? 0.0 : Double(quoteChars.intersection(pChars).count) / Double(quoteChars.count)
                let distPenalty = Double(abs(cursor - ann.locationHint)) / 1200.0
                let score = overlap - distPenalty * 0.35
                if overlap >= 0.22 || abs(cursor - ann.locationHint) <= 120 {
                    if bestCandidate == nil || score > bestCandidate!.score {
                        bestCandidate = (trimmed, cursor, score)
                    }
                }
            }
            cursor += paraLen + 1
        }
        if let best = bestCandidate {
            return (best.text, best.location)
        }
        return nil
    }

    func locateAnnotation(_ item: ChapterAnnotation) {
        if let range = findBestRange(of: item.quote, near: item.locationHint, in: draftText) {
            focusRequest = (UUID(), range)
            return
        }
        if let rev = item.revisedTo, !rev.isEmpty,
           let range = findBestRange(of: rev, near: item.revisedLocationHint ?? item.locationHint, in: draftText) {
            focusRequest = (UUID(), range)
            return
        }
        let nsLen = (draftText as NSString).length
        if nsLen > 0 {
            let clamped = min(max(0, item.revisedLocationHint ?? item.locationHint), max(0, nsLen - 1))
            let lineRange = (draftText as NSString).lineRange(for: NSRange(location: clamped, length: 0))
            focusRequest = (UUID(), lineRange)
            flashStatus("原句已修改，已定位到原位置附近")
        } else {
            flashStatus("原文中未找到该摘录")
        }
    }

    func findBestRange(of quote: String, near hint: Int, in text: String) -> NSRange? {
        guard !quote.isEmpty else { return nil }
        let ns = text as NSString
        var searchRange = NSRange(location: 0, length: ns.length)
        var best: NSRange?
        var bestDist = Int.max
        while searchRange.location < ns.length {
            let found = ns.range(of: quote, options: [], range: searchRange)
            if found.location == NSNotFound { break }
            let dist = abs(found.location - hint)
            if dist < bestDist {
                bestDist = dist
                best = found
            }
            let nextLoc = found.location + max(1, found.length)
            if nextLoc >= ns.length { break }
            searchRange = NSRange(location: nextLoc, length: ns.length - nextLoc)
        }
        return best
    }

    func copyUnresolvedAnnotationsMarkdown() -> String {
        let open = activeAnnotations.filter { !$0.resolved }
        guard !open.isEmpty, let doc = activeDoc else { return "" }
        var lines = ["【\(doc.title) · 待处理批注（共 \(open.count) 条）】"]
        for (i, ann) in open.enumerated() {
            lines.append("\(i + 1). [\(ann.tag.rawValue)] 原文：「\(ann.quote)」")
            lines.append("   意见：\(ann.note)")
        }
        return lines.joined(separator: "\n")
    }

    private func annotationsFile(root: URL) -> URL {
        root.appendingPathComponent(".书稿协作").appendingPathComponent("annotations.json")
    }

    private func loadAnnotations(root: URL) {
        let file = annotationsFile(root: root)
        guard let data = try? Data(contentsOf: file),
              let decoded = try? JSONDecoder().decode([ChapterAnnotation].self, from: data) else {
            annotations = []
            return
        }
        annotations = decoded
    }

    private func persistAnnotations() {
        guard let root = rootURL else { return }
        let file = annotationsFile(root: root)
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(annotations)
            try data.write(to: file, options: .atomic)
        } catch {
            flashStatus("批注保存失败：\(error.localizedDescription)")
        }
    }

    func flashStatus(_ text: String) {
        statusBanner = text
        let snapshot = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) { [weak self] in
            if self?.statusBanner == snapshot { self?.statusBanner = "" }
        }
    }

    func submitCurrentForReview(question: String, desk: DeskModel) -> Bool {
        guard let doc = activeDoc, let root = rootURL else { return false }
        if hasUnsavedChanges { _ = saveCurrent() }
        let folder = root.appendingPathComponent("送审").appendingPathComponent(doc.book)
        let formatter = DateFormatter()
        formatter.dateFormat = "MMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let filename = "\(doc.title)·审校送审-\(stamp).md"
        let dest = folder.appendingPathComponent(filename)

        var payloadParts: [String] = []
        let trimmedQ = question.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedQ.isEmpty {
            payloadParts.append("【审读重点】\n\(trimmedQ)")
        }
        payloadParts.append("【本章正文】\n\(draftText)")
        let payload = payloadParts.joined(separator: "\n\n")

        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try payload.write(to: dest, atomically: true, encoding: .utf8)
            flashStatus("已送审至队列：\(filename)")
            return true
        } catch {
            desk.notice = "送审写入失败：\(error.localizedDescription)"
            return false
        }
    }
}

// MARK: - AppKit NSTextView Wrapper (Book-like Editor + Selection + Annotation Highlights)

final class AnnotatableTextView: NSTextView {
    var onRequestAnnotate: (() -> Void)?

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        if selectedRange().length > 0 {
            let item = NSMenuItem(title: "添加批注…", action: #selector(triggerAnnotate), keyEquivalent: "")
            item.target = self
            menu.insertItem(item, at: 0)
            menu.insertItem(.separator(), at: 1)
        }
        return menu
    }

    @objc private func triggerAnnotate() {
        onRequestAnnotate?()
    }
}

struct EditorialTextView: NSViewRepresentable {
    var docID: String
    var savedProgress: Double
    var scrollTopRequestID: UUID?
    @Binding var text: String
    @Binding var selectedSnippet: String
    @Binding var selectedRange: NSRange
    var annotations: [ChapterAnnotation]
    var focusRequest: (id: UUID, range: NSRange)?
    var fontSize: Double
    var lineSpacing: Double
    var useSerif: Bool
    var theme: PaperTheme
    var onRequestAnnotate: () -> Void
    var onScrollProgressChange: (String, Double) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = theme.backgroundNS
        scroll.contentView.postsBoundsChangedNotifications = true

        let tv = AnnotatableTextView()
        tv.isEditable = true
        tv.isSelectable = true
        tv.isRichText = false
        tv.allowsUndo = true
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.containerSize = NSSize(width: 680, height: CGFloat.greatestFiniteMagnitude)
        tv.delegate = context.coordinator
        tv.onRequestAnnotate = onRequestAnnotate

        scroll.documentView = tv
        context.coordinator.scrollView = scroll
        context.coordinator.textView = tv
        context.coordinator.currentDocID = docID
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.boundsDidChange(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scroll.contentView
        )

        applyStyling(to: tv, in: scroll)
        tv.string = text
        applyAnnotationHighlights(to: tv)
        context.coordinator.restoreScroll(ratio: savedProgress, in: scroll, tv: tv)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let tv = context.coordinator.textView else { return }
        tv.onRequestAnnotate = onRequestAnnotate

        let switchedDoc = (context.coordinator.currentDocID != docID)
        if switchedDoc {
            context.coordinator.currentDocID = docID
            context.coordinator.isRestoringScroll = true
        }

        // Never overwrite while user is composing CJK IME text
        if !tv.hasMarkedText() && tv.string != text {
            let prevSelection = tv.selectedRange()
            context.coordinator.isUpdatingFromSwiftUI = true
            tv.string = text
            context.coordinator.didReplaceFullText = true
            let newLoc = switchedDoc ? 0 : min(prevSelection.location, (text as NSString).length)
            tv.setSelectedRange(NSRange(location: newLoc, length: 0))
            context.coordinator.isUpdatingFromSwiftUI = false
        }

        let styleKey = "\(fontSize)-\(lineSpacing)-\(useSerif)-\(theme.rawValue)"
        let docReloaded = context.coordinator.didReplaceFullText
        context.coordinator.didReplaceFullText = false
        let needsFullStyle = (context.coordinator.lastStyleKey != styleKey) || docReloaded || switchedDoc
        if needsFullStyle {
            context.coordinator.lastStyleKey = styleKey
        }
        applyStyling(to: tv, in: scroll, restyleFullText: needsFullStyle)
        applyAnnotationHighlights(to: tv)

        if switchedDoc {
            context.coordinator.restoreScroll(ratio: savedProgress, in: scroll, tv: tv)
        }

        if let topID = scrollTopRequestID, context.coordinator.lastHandledScrollTopID != topID {
            context.coordinator.lastHandledScrollTopID = topID
            context.coordinator.restoreScroll(ratio: 0.0, in: scroll, tv: tv)
            onScrollProgressChange(docID, 0.0)
        }

        if let req = focusRequest, context.coordinator.lastHandledFocusID != req.id {
            context.coordinator.lastHandledFocusID = req.id
            let nsLen = (tv.string as NSString).length
            if req.range.location + req.range.length <= nsLen {
                tv.setSelectedRange(req.range)
                tv.scrollRangeToVisible(req.range)
                tv.showFindIndicator(for: req.range)
                tv.window?.makeFirstResponder(tv)
            }
        }
    }

    private func applyStyling(to tv: NSTextView, in scroll: NSScrollView, restyleFullText: Bool = true) {
        scroll.backgroundColor = theme.backgroundNS
        tv.backgroundColor = theme.backgroundNS
        tv.insertionPointColor = theme.textNS

        let font: NSFont = {
            if useSerif {
                return NSFont(name: "Songti SC", size: fontSize)
                    ?? NSFont(name: "STSong", size: fontSize)
                    ?? NSFont.systemFont(ofSize: fontSize)
            } else {
                return NSFont(name: "PingFang SC", size: fontSize)
                    ?? NSFont.systemFont(ofSize: fontSize)
            }
        }()

        let para = NSMutableParagraphStyle()
        para.lineSpacing = lineSpacing
        para.paragraphSpacing = fontSize * 0.42

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: theme.textNS,
            .paragraphStyle: para
        ]

        tv.typingAttributes = attrs
        if restyleFullText, let storage = tv.textStorage, storage.length > 0, !tv.hasMarkedText() {
            storage.beginEditing()
            storage.addAttributes(attrs, range: NSRange(location: 0, length: storage.length))
            storage.endEditing()
        }

        // Center text cleanly with book-like comfortable column width (~740pt max)
        let visibleW = scroll.bounds.width
        let horizontalInset = max(28, (visibleW - 740) / 2)
        tv.textContainerInset = NSSize(width: horizontalInset, height: 22)
    }

    private func applyAnnotationHighlights(to tv: NSTextView) {
        guard let lm = tv.layoutManager else { return }
        let fullLen = (tv.string as NSString).length
        let fullRange = NSRange(location: 0, length: fullLen)
        lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: fullRange)
        lm.removeTemporaryAttribute(.underlineStyle, forCharacterRange: fullRange)
        lm.removeTemporaryAttribute(.underlineColor, forCharacterRange: fullRange)

        let ns = tv.string as NSString
        for ann in annotations {
            let target: String
            let hint: Int
            let isRevisedHighlight: Bool
            if !ann.resolved && !ann.quote.isEmpty {
                target = ann.quote
                hint = ann.locationHint
                isRevisedHighlight = false
            } else if ann.resolved, let rev = ann.revisedTo, !rev.isEmpty, !rev.hasPrefix("（原句已") {
                target = rev
                hint = ann.revisedLocationHint ?? ann.locationHint
                isRevisedHighlight = true
            } else {
                continue
            }
            var search = NSRange(location: 0, length: fullLen)
            var best: NSRange?
            var bestDist = Int.max
            while search.location < fullLen {
                let found = ns.range(of: target, options: [], range: search)
                if found.location == NSNotFound { break }
                let d = abs(found.location - hint)
                if d < bestDist { bestDist = d; best = found }
                let next = found.location + max(1, found.length)
                if next >= fullLen { break }
                search = NSRange(location: next, length: fullLen - next)
            }
            if let range = best {
                if isRevisedHighlight {
                    let greenHighlight = theme == .night
                        ? NSColor.systemGreen.withAlphaComponent(0.20)
                        : NSColor.systemGreen.withAlphaComponent(0.16)
                    lm.addTemporaryAttribute(.backgroundColor, value: greenHighlight, forCharacterRange: range)
                } else {
                    let highlightColor = theme == .night
                        ? NSColor.systemOrange.withAlphaComponent(0.28)
                        : NSColor.systemYellow.withAlphaComponent(0.32)
                    lm.addTemporaryAttribute(.backgroundColor, value: highlightColor, forCharacterRange: range)
                    lm.addTemporaryAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, forCharacterRange: range)
                    lm.addTemporaryAttribute(.underlineColor, value: NSColor.systemOrange.withAlphaComponent(0.7), forCharacterRange: range)
                }
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: EditorialTextView
        weak var scrollView: NSScrollView?
        weak var textView: AnnotatableTextView?
        var currentDocID: String = ""
        var isUpdatingFromSwiftUI = false
        var isRestoringScroll = false
        var didReplaceFullText = false
        var lastStyleKey: String = ""
        var lastHandledFocusID: UUID?
        var lastHandledScrollTopID: UUID?

        init(_ parent: EditorialTextView) { self.parent = parent }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        func restoreScroll(ratio: Double, in scroll: NSScrollView, tv: NSTextView) {
            isRestoringScroll = true
            let clamped = min(1.0, max(0.0, ratio))
            DispatchQueue.main.async { [weak self, weak scroll, weak tv] in
                guard let self, let scroll, let tv else { return }
                if let lm = tv.layoutManager, let tc = tv.textContainer {
                    lm.ensureLayout(for: tc)
                }
                tv.sizeToFit()
                let docH = tv.frame.height
                let clipH = scroll.contentView.bounds.height
                let maxY = max(0, docH - clipH)
                let targetY = clamped <= 0.002 ? 0 : clamped * maxY
                scroll.contentView.scroll(to: NSPoint(x: 0, y: targetY))
                scroll.reflectScrolledClipView(scroll.contentView)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                    self?.isRestoringScroll = false
                }
            }
        }

        @objc func boundsDidChange(_ notification: Notification) {
            guard !isRestoringScroll, !isUpdatingFromSwiftUI,
                  let scroll = scrollView, let tv = textView else { return }
            let docH = tv.frame.height
            let clipH = scroll.contentView.bounds.height
            let maxY = docH - clipH
            guard maxY > 24 else { return }
            let y = scroll.contentView.bounds.origin.y
            let ratio = min(1.0, max(0.0, Double(y / maxY)))
            let activeID = currentDocID
            DispatchQueue.main.async {
                self.parent.onScrollProgressChange(activeID, ratio)
            }
        }

        func textDidChange(_ notification: Notification) {
            guard !isUpdatingFromSwiftUI, let tv = textView, !tv.hasMarkedText() else { return }
            let newStr = tv.string
            if parent.text != newStr {
                parent.text = newStr
            }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = textView else { return }
            let range = tv.selectedRange()
            let ns = tv.string as NSString
            let snippet: String
            if range.length > 0 && range.location + range.length <= ns.length {
                snippet = ns.substring(with: range)
            } else {
                snippet = ""
            }
            DispatchQueue.main.async {
                self.parent.selectedRange = range
                self.parent.selectedSnippet = snippet
            }
        }
    }
}

// MARK: - Editorial Studio Main View

enum CenterCanvasMode: String, CaseIterable {
    case edit = "沉浸审校"
    case diff = "改动对比"
}

enum InspectorTab: String, CaseIterable {
    case annotations = "批注"
    case replies = "审稿意见"
    case reference = "对照稿件"
}

struct ReviewStudioView: View {
    @ObservedObject var desk: DeskModel
    @ObservedObject var store: EditorialStore

    @State private var canvasMode: CenterCanvasMode = .edit
    @State private var showShelf: Bool = true
    @State private var showInspector: Bool = false
    @State private var inspectorTab: InspectorTab = .annotations
    @State private var showTypographyPopover: Bool = false
    @State private var showAddAnnotationSheet: Bool = false
    @State private var showSubmitSheet: Bool = false
    @State private var showRevertAlert: Bool = false
    @State private var diffAgainstSaved: Bool = false
    @State private var diffChangesOnly: Bool = true
    @State private var shelfSearch: String = ""
    @State private var collapsedGroups: Set<String> = []
    @State private var expandedSecondaryGroups: Set<String> = []
    @State private var scrollTopRequestID: UUID? = nil

    private let ink = Color(red: 0.13, green: 0.33, blue: 0.29)

    var body: some View {
        HSplitView {
            // Left: Collapsible Book & Chapter Shelf
            if showShelf {
                shelfSidebar
                    .frame(minWidth: 195, idealWidth: 225, maxWidth: 290)
            }

            // Center: Reading/Editing Canvas or Diff View
            centerWorkspace
                .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)

            // Right: Collapsible Inspector (Annotations / Review Replies / Cross-Doc Reference)
            if showInspector {
                ReferenceInspectorView(
                    store: store,
                    desk: desk,
                    activeTab: $inspectorTab,
                    onJumpToEdit: { canvasMode = .edit },
                    onCollapse: { withAnimation(.easeInOut(duration: 0.16)) { showInspector = false } }
                )
                .frame(minWidth: 265, idealWidth: 310, maxWidth: 420)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { store.loadLibrary(root: desk.root) }
        .onChange(of: desk.root) { store.loadLibrary(root: desk.root) }
        .sheet(isPresented: $showAddAnnotationSheet) {
            AddAnnotationSheet(
                quote: store.selectedSelection,
                onSave: { note, tag in
                    store.addAnnotation(quote: store.selectedSelection, range: store.selectedRange, note: note, tag: tag)
                    showInspector = true
                    inspectorTab = .annotations
                }
            )
        }
        .sheet(isPresented: $showSubmitSheet) {
            SubmitChapterSheet(store: store, desk: desk)
        }
        .alert("尚未保存当前章节", isPresented: Binding(
            get: { store.pendingDocSwitch != nil },
            set: { if !$0 { store.pendingDocSwitch = nil } }
        )) {
            Button("保存并切换") {
                if store.saveCurrent(), let target = store.pendingDocSwitch {
                    store.pendingDocSwitch = nil
                    store.openImmediately(target)
                }
            }
            Button("放弃修改", role: .destructive) {
                if let target = store.pendingDocSwitch {
                    store.pendingDocSwitch = nil
                    store.openImmediately(target)
                }
            }
            Button("取消", role: .cancel) { store.pendingDocSwitch = nil }
        } message: {
            Text("「\(store.activeDoc?.title ?? "")」有未保存的改动，切换章节前要保存吗？")
        }
        .alert("确认还原整章？", isPresented: $showRevertAlert) {
            Button("还原", role: .destructive) { store.revertAllToBaseline(useSaved: diffAgainstSaved) }
            Button("取消", role: .cancel) {}
        } message: {
            Text(diffAgainstSaved ? "将撤销上次保存后的所有修改。" : "将把本章内容还原到本次打开时的状态。")
        }
    }

    // MARK: Left Shelf Sidebar
    private var shelfSidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("筛选章节或设定", text: $shelfSearch)
                    .textFieldStyle(.roundedBorder)
                Button { store.rescan() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("重新扫描书房目录")
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)

            if store.books.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("书房中暂无书稿").font(.headline)
                    Text("把正文章节放到 `资料/<书名>/正文/` 或 `定稿归档/<书名>/` 后点击刷新即可开始审校。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(16)
                Spacer()
            } else {
                List {
                    ForEach(store.books) { book in
                        let filteredChapters = filterDocs(book.chapters)
                        let filteredOutlines = filterDocs(book.outlines)
                        let filteredArchived = filterDocs(book.archived)
                        if !filteredChapters.isEmpty || !filteredOutlines.isEmpty || !filteredArchived.isEmpty {
                            Section {
                                if !filteredChapters.isEmpty {
                                    DisclosureGroup("正文（\(filteredChapters.count)）", isExpanded: primaryGroupBinding(book.id + ":ch")) {
                                        ForEach(filteredChapters) { doc in shelfRow(doc) }
                                    }
                                }
                                if !filteredOutlines.isEmpty {
                                    DisclosureGroup("设定与大纲（\(filteredOutlines.count)）", isExpanded: secondaryGroupBinding(book.id + ":out")) {
                                        ForEach(filteredOutlines) { doc in shelfRow(doc) }
                                    }
                                }
                                if !filteredArchived.isEmpty {
                                    DisclosureGroup("定稿归档（\(filteredArchived.count)）", isExpanded: secondaryGroupBinding(book.id + ":arc")) {
                                        ForEach(filteredArchived) { doc in shelfRow(doc) }
                                    }
                                }
                            } header: {
                                Text(book.name)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(ink)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
                Divider()
                HStack(spacing: 10) {
                    Label("模型已审", systemImage: "checkmark.seal.fill")
                        .foregroundStyle(.blue)
                    Label("我已阅完", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Spacer()
                }
                .font(.caption2)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
        }
    }

    private func primaryGroupBinding(_ key: String) -> Binding<Bool> {
        Binding(
            get: { !shelfSearch.isEmpty || !collapsedGroups.contains(key) },
            set: { expanded in
                if expanded { collapsedGroups.remove(key) } else { collapsedGroups.insert(key) }
            }
        )
    }

    private func secondaryGroupBinding(_ key: String) -> Binding<Bool> {
        Binding(
            get: { !shelfSearch.isEmpty || expandedSecondaryGroups.contains(key) },
            set: { expanded in
                if expanded { expandedSecondaryGroups.insert(key) } else { expandedSecondaryGroups.remove(key) }
            }
        )
    }

    private func filterDocs(_ docs: [ManuscriptDoc]) -> [ManuscriptDoc] {
        guard !shelfSearch.trimmingCharacters(in: .whitespaces).isEmpty else { return docs }
        return docs.filter {
            $0.title.localizedCaseInsensitiveContains(shelfSearch)
                || $0.book.localizedCaseInsensitiveContains(shelfSearch)
        }
    }

    private func shelfRow(_ doc: ManuscriptDoc) -> some View {
        let isSelected = store.activeDoc?.id == doc.id
        let isDirty = isSelected && store.hasUnsavedChanges
        let openNotes = store.unresolvedCount(for: doc.id)
        let aiModels = store.aiReviewedModels(for: doc)
        let authorRead = store.isAuthorRead(doc)
        let pct = Int(round(store.progress(for: doc.id) * 100))

        return Button {
            store.requestOpen(doc)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: doc.category.icon)
                    .font(.caption)
                    .foregroundStyle(isSelected ? ink : .secondary)
                Text(doc.title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if isDirty {
                    Circle().fill(Color.orange).frame(width: 6, height: 6).help("有未保存修改")
                }
                if !authorRead && pct >= 3 {
                    Text("\(pct)%")
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .help("上次阅读进度：\(pct)%")
                }
                if openNotes > 0 {
                    Text("\(openNotes)")
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(0.18), in: Capsule())
                        .foregroundStyle(.orange)
                        .help("\(openNotes) 条未解决批注")
                }
                if !aiModels.isEmpty {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(aiModels.count >= 2 ? Color.teal : Color.blue)
                        .help("模型已审查：" + aiModels.joined(separator: "、"))
                }
                if authorRead {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.green)
                        .help("我已阅完（右键可切换）")
                }
            }
            .padding(.vertical, 3)
            .padding(.horizontal, 6)
            .background(isSelected ? ink.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(authorRead ? "取消「我已阅完」标记" : "标记为「我已阅完」 ✓") {
                store.toggleAuthorRead(doc)
            }
        }
    }

    // MARK: Center Workspace
    private var centerWorkspace: some View {
        let openNotes = store.activeAnnotations.filter { !$0.resolved }.count
        return VStack(spacing: 0) {
            if let doc = store.activeDoc {
                // Compact single-row Editorial Toolbar (never expands vertically)
                HStack(spacing: 8) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) { showShelf.toggle() }
                    } label: {
                        Image(systemName: "sidebar.left")
                    }
                    .help(showShelf ? "收起左侧目录" : "展开左侧目录")

                    let aiModels = store.aiReviewedModels(for: doc)
                    let authorRead = store.isAuthorRead(doc)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(doc.title)
                                .font(.system(size: 14, weight: .semibold, design: .serif))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            if store.hasUnsavedChanges {
                                Text("未保存")
                                    .font(.caption2)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.orange.opacity(0.16), in: Capsule())
                                    .foregroundStyle(.orange)
                            }
                            if !aiModels.isEmpty {
                                Button {
                                    inspectorTab = .replies
                                    withAnimation(.easeInOut(duration: 0.16)) { showInspector = true }
                                } label: {
                                    Label(aiModels.joined(separator: "·"), systemImage: "checkmark.seal.fill")
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background((aiModels.count >= 2 ? Color.teal : Color.blue).opacity(0.14), in: Capsule())
                                        .foregroundStyle(aiModels.count >= 2 ? Color.teal : Color.blue)
                                }
                                .buttonStyle(.plain)
                                .help("模型已审查（" + aiModels.joined(separator: "、") + "），点击查看审稿意见")
                            }
                        }
                        let curPct = Int(round(store.progress(for: doc.id) * 100))
                        HStack(spacing: 6) {
                            Text("\(store.wordCount) 字 · \(curPct >= 96 ? "已读至章尾" : (curPct > 0 ? "已读 \(curPct)%" : "未开始阅读"))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            if curPct >= 5 && canvasMode == .edit {
                                Button {
                                    scrollTopRequestID = UUID()
                                } label: {
                                    Label("回顶部", systemImage: "arrow.up.to.line")
                                        .font(.caption2)
                                }
                                .buttonStyle(.link)
                                .help("回到本章开头")
                            }
                        }
                    }
                    .layoutPriority(1)

                    Spacer(minLength: 6)

                    Button {
                        store.toggleAuthorRead(doc)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: authorRead ? "checkmark.circle.fill" : "checkmark.circle")
                                .foregroundStyle(authorRead ? .green : .secondary)
                            Text(authorRead ? "已阅" : "标为已阅")
                                .font(.caption)
                        }
                    }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .help(authorRead ? "已标记我已阅完，点击可取消 (⌘⇧R)" : "标记本章我已阅读审查完成 (⌘⇧R)")

                    Picker("画布", selection: $canvasMode) {
                        ForEach(CenterCanvasMode.allCases, id: \.self) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 152)

                    if canvasMode == .edit {
                        Button {
                            showAddAnnotationSheet = true
                        } label: {
                            Image(systemName: "highlighter")
                        }
                        .disabled(store.selectedSelection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .keyboardShortcut("m", modifiers: [.command, .shift])
                        .help("选中正文片段后添加划词批注 (⌘⇧M)")

                        Button {
                            showTypographyPopover.toggle()
                        } label: {
                            Image(systemName: "textformat.size")
                        }
                        .help("排版与纸面设置")
                        .popover(isPresented: $showTypographyPopover, arrowEdge: .bottom) {
                            TypographyPopover(store: store)
                        }
                    }

                    Button {
                        _ = store.saveCurrent()
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                    }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!store.hasUnsavedChanges)
                    .help("保存回原 Markdown 文件 (⌘S)")

                    Button {
                        showSubmitSheet = true
                    } label: {
                        Image(systemName: "paperplane")
                    }
                    .disabled(!desk.ready)
                    .help("手动将当前章节送交后台模型审读")

                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) { showInspector.toggle() }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "sidebar.right")
                            Text(showInspector ? "收起" : "批注/参考")
                                .font(.caption)
                            if !showInspector && openNotes > 0 {
                                Text("\(openNotes)")
                                    .font(.system(size: 10, weight: .bold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.orange, in: Capsule())
                                    .foregroundStyle(.white)
                            }
                        }
                    }
                    .keyboardShortcut("i", modifiers: [.command, .option])
                    .help(showInspector ? "收起右侧批注与参考栏 (⌘⌥I)" : "展开右侧批注与参考栏 (⌘⌥I)")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.bar)
                .fixedSize(horizontal: false, vertical: true)

                Divider()

                // Slim reminder bar when right panel is collapsed and chapter has unresolved annotations
                if !showInspector && openNotes > 0 {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.bubble.fill")
                            .foregroundStyle(.orange)
                        Text("本章有 \(openNotes) 条未解决批注")
                            .font(.caption)
                            .foregroundStyle(.primary)
                        Spacer()
                        Button("展开查看") {
                            inspectorTab = .annotations
                            withAnimation(.easeInOut(duration: 0.16)) { showInspector = true }
                        }
                        .font(.caption.weight(.medium))
                        .buttonStyle(.link)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 5)
                    .background(Color.orange.opacity(0.10))
                    .fixedSize(horizontal: false, vertical: true)
                    Divider()
                }

                // Canvas Body (explicitly fills remaining vertical space)
                Group {
                    if canvasMode == .edit {
                        EditorialTextView(
                            docID: doc.id,
                            savedProgress: store.progress(for: doc.id),
                            scrollTopRequestID: scrollTopRequestID,
                            text: $store.draftText,
                            selectedSnippet: $store.selectedSelection,
                            selectedRange: $store.selectedRange,
                            annotations: store.activeAnnotations,
                            focusRequest: store.focusRequest,
                            fontSize: store.fontSize,
                            lineSpacing: store.lineSpacing,
                            useSerif: store.useSerif,
                            theme: store.theme,
                            onRequestAnnotate: {
                                if !store.selectedSelection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    showAddAnnotationSheet = true
                                }
                            },
                            onScrollProgressChange: { id, ratio in
                                store.updateReadingProgress(for: id, ratio: ratio)
                            }
                        )
                    } else {
                        EditorialDiffView(
                            store: store,
                            diffAgainstSaved: $diffAgainstSaved,
                            changesOnly: $diffChangesOnly,
                            onRequestRevertAll: { showRevertAlert = true }
                        )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)

                // Subtle Editorial Status Strip
                if !store.statusBanner.isEmpty || !store.selectedSelection.isEmpty {
                    Divider()
                    HStack(spacing: 12) {
                        if !store.statusBanner.isEmpty {
                            Label(store.statusBanner, systemImage: "checkmark.circle.fill")
                                .foregroundStyle(ink)
                        } else {
                            let selLen = store.selectedSelection.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.count
                            Text("已选中 \(selLen) 字 · 按 ⌘⇧M 或右键可添加批注")
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let savedAt = store.lastSavedAt {
                            Text("上次保存 \(savedAt.formatted(date: .omitted, time: .shortened))")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(.bar)
                    .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(ink)
                    Text("从左侧选择一章开始审校")
                        .font(.system(size: 20, weight: .medium, design: .serif))
                    Text("支持沉浸排版、直接改字、划词批注与红绿改动对比。")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Typography Popover

struct TypographyPopover: View {
    @ObservedObject var store: EditorialStore

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("纸面与排版").font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                Text("纸面底色").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    ForEach(PaperTheme.allCases) { t in
                        Button {
                            store.theme = t
                            store.saveTypographyPrefs()
                        } label: {
                            VStack(spacing: 4) {
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(t.backgroundSwiftUI)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .stroke(store.theme == t ? Color.accentColor : Color.gray.opacity(0.35), lineWidth: store.theme == t ? 2 : 1)
                                    )
                                    .frame(width: 44, height: 28)
                                Text(t.rawValue).font(.caption2)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Picker("字体风格", selection: $store.useSerif) {
                Text("宋体（书卷）").tag(true)
                Text("黑体（清爽）").tag(false)
            }
            .pickerStyle(.segmented)
            .onChange(of: store.useSerif) { store.saveTypographyPrefs() }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("字号").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int(store.fontSize)) pt").font(.caption).monospacedDigit()
                }
                Slider(value: $store.fontSize, in: 14...24, step: 1)
                    .onChange(of: store.fontSize) { store.saveTypographyPrefs() }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("行距").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int(store.lineSpacing)) pt").font(.caption).monospacedDigit()
                }
                Slider(value: $store.lineSpacing, in: 4...18, step: 1)
                    .onChange(of: store.lineSpacing) { store.saveTypographyPrefs() }
            }
        }
        .padding(16)
        .frame(width: 250)
    }
}

// MARK: - Diff View

struct EditorialDiffView: View {
    @ObservedObject var store: EditorialStore
    @Binding var diffAgainstSaved: Bool
    @Binding var changesOnly: Bool
    var onRequestRevertAll: () -> Void

    private var summary: DiffSummary {
        let base = diffAgainstSaved ? store.savedText : store.sessionBaseline
        return EditorialDiffEngine.compute(oldText: base, newText: store.draftText)
    }

    var body: some View {
        let diff = summary
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("对比基线", selection: $diffAgainstSaved) {
                    Text("对比打开时").tag(false)
                    Text("对比上次保存").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 190)

                Toggle("只看改动处", isOn: $changesOnly)
                    .toggleStyle(.checkbox)
                    .font(.caption)

                Spacer()

                HStack(spacing: 8) {
                    Text("+\(diff.addedChars) 字").foregroundStyle(.green)
                    Text("-\(diff.removedChars) 字").foregroundStyle(.red)
                    Text("共 \(diff.changeCount) 处").foregroundStyle(.secondary)
                }
                .font(.caption.monospacedDigit())

                Button("设为新基线") { store.resetSessionBaseline() }
                    .font(.caption)
                    .disabled(diffAgainstSaved || !store.hasSessionChanges)

                Button("全部还原") { onRequestRevertAll() }
                    .font(.caption)
                    .disabled(diff.changeCount == 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            if diff.changeCount == 0 {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(.teal)
                    Text(diffAgainstSaved ? "当前内容与磁盘已保存版本完全一致" : "本次打开后尚无改动")
                        .font(.headline)
                    Text("回到「沉浸审校」修改正文后，这里会自动以红绿高亮标出每一处增删。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(diff.hunks) { hunk in
                            if !changesOnly || hunk.isChange {
                                diffCard(hunk)
                            }
                        }
                    }
                    .padding(.horizontal, 28)
                    .padding(.vertical, 20)
                    .frame(maxWidth: 820, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                .background(store.theme.backgroundSwiftUI)
            }
        }
    }

    @ViewBuilder
    private func diffCard(_ hunk: DiffHunk) -> some View {
        switch hunk.kind {
        case .unchanged(let line):
            if !line.isEmpty {
                Text(line)
                    .font(.system(size: max(14, store.fontSize - 1), design: store.useSerif ? .serif : .default))
                    .foregroundStyle(store.theme.textSwiftUI.opacity(0.62))
                    .lineSpacing(6)
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
            }

        case .modified(_, _, _, _, let segments):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("修改").font(.caption2.bold()).foregroundStyle(.orange)
                    Spacer()
                    Button("还原此段") {
                        store.draftText = EditorialDiffEngine.revertHunk(hunk, in: store.draftText)
                        store.flashStatus("已还原该段改动")
                    }
                    .font(.caption2)
                    .buttonStyle(.link)
                }
                inlineAttributedText(segments)
                    .font(.system(size: store.fontSize, design: store.useSerif ? .serif : .default))
                    .lineSpacing(7)
                    .textSelection(.enabled)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.25), lineWidth: 1))

        case .deleted(let oldLine, _):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("删除段落").font(.caption2.bold()).foregroundStyle(.red)
                    Spacer()
                    Button("恢复此段") {
                        store.draftText = EditorialDiffEngine.revertHunk(hunk, in: store.draftText)
                        store.flashStatus("已恢复被删段落")
                    }
                    .font(.caption2)
                    .buttonStyle(.link)
                }
                Text(oldLine.isEmpty ? "（空行）" : oldLine)
                    .strikethrough(true, color: .red)
                    .foregroundStyle(.red)
                    .font(.system(size: store.fontSize, design: store.useSerif ? .serif : .default))
                    .lineSpacing(7)
                    .textSelection(.enabled)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.red.opacity(0.25), lineWidth: 1))

        case .inserted(let newLine, _):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("新增段落").font(.caption2.bold()).foregroundStyle(.green)
                    Spacer()
                    Button("撤销新增") {
                        store.draftText = EditorialDiffEngine.revertHunk(hunk, in: store.draftText)
                        store.flashStatus("已撤销新增段落")
                    }
                    .font(.caption2)
                    .buttonStyle(.link)
                }
                Text(newLine.isEmpty ? "（空行）" : newLine)
                    .foregroundStyle(Color(red: 0.08, green: 0.48, blue: 0.22))
                    .font(.system(size: store.fontSize, design: store.useSerif ? .serif : .default))
                    .lineSpacing(7)
                    .textSelection(.enabled)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.green.opacity(0.25), lineWidth: 1))
        }
    }

    private func inlineAttributedText(_ segments: [InlineSegment]) -> Text {
        var result = AttributedString()
        for seg in segments {
            var part = AttributedString(seg.text)
            switch seg.kind {
            case .same:
                part.foregroundColor = store.theme.textSwiftUI
            case .removed:
                part.foregroundColor = .red
                part.backgroundColor = Color.red.opacity(0.14)
                part.strikethroughStyle = .single
            case .added:
                part.foregroundColor = Color(red: 0.05, green: 0.46, blue: 0.20)
                part.backgroundColor = Color.green.opacity(0.16)
            }
            result.append(part)
        }
        return Text(result)
    }
}

// MARK: - Right-Side Reference Inspector

struct ReferenceInspectorView: View {
    @ObservedObject var store: EditorialStore
    @ObservedObject var desk: DeskModel
    @Binding var activeTab: InspectorTab
    var onJumpToEdit: () -> Void
    var onCollapse: () -> Void

    @State private var showResolvedAnnotations = true
    @State private var editingAnnotation: ChapterAnnotation? = nil
    @State private var selectedReplyID: String = ""
    @State private var selectedRefDocID: String = ""
    @State private var replyContent: String = ""
    @State private var refDocContent: String = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Picker("参考栏", selection: $activeTab) {
                    ForEach(InspectorTab.allCases, id: \.self) { tab in
                        Text(tabLabel(tab)).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Button(action: onCollapse) {
                    Image(systemName: "xmark")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("收起右侧参考栏")
            }
            .padding(10)
            .fixedSize(horizontal: false, vertical: true)

            Divider()

            switch activeTab {
            case .annotations:
                annotationsPane
            case .replies:
                repliesPane
            case .reference:
                crossDocPane
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: store.reviewReplies) { syncDefaultReply() }
        .onChange(of: store.activeDoc) {
            syncDefaultReply()
            syncDefaultRefDoc()
        }
        .onAppear {
            syncDefaultReply()
            syncDefaultRefDoc()
        }
        .sheet(item: $editingAnnotation) { item in
            EditAnnotationSheet(annotation: item) { newNote, newTag in
                store.updateAnnotationNote(item, note: newNote, tag: newTag)
            }
        }
    }

    private func tabLabel(_ tab: InspectorTab) -> String {
        if tab == .annotations {
            let n = store.activeAnnotations.filter { !$0.resolved }.count
            return n > 0 ? "批注 (\(n))" : "批注"
        }
        if tab == .replies {
            let n = store.reviewReplies.count
            return n > 0 ? "审稿 (\(n))" : "审稿意见"
        }
        return tab.rawValue
    }

    // Tab 1: Annotations
    private var annotationsPane: some View {
        let items = store.activeAnnotations.filter { showResolvedAnnotations || !$0.resolved }
        return VStack(spacing: 0) {
            HStack {
                Toggle("显示已解决", isOn: $showResolvedAnnotations)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                Spacer()
                Button("复制未解决") {
                    let md = store.copyUnresolvedAnnotationsMarkdown()
                    if !md.isEmpty {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(md, forType: .string)
                        store.flashStatus("已复制未解决批注到剪贴板")
                    }
                }
                .font(.caption)
                .buttonStyle(.link)
                .disabled(store.activeAnnotations.filter { !$0.resolved }.isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            if items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "highlighter")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("暂无批注").font(.callout.bold())
                    Text("在正文中选中任意一句，右键点「添加批注…」或按 ⌘⇧M，就能记下要改的问题。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(items) { item in
                            annotationCard(item)
                        }
                    }
                    .padding(12)
                }
            }
        }
    }

    private func annotationCard(_ item: ChapterAnnotation) -> some View {
        let hasRevision = !(item.revisedTo ?? "").isEmpty
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(item.tag.rawValue)
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(item.tag.color.opacity(0.14), in: Capsule())
                    .foregroundStyle(item.tag.color)
                if hasRevision {
                    Text("已改")
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.16), in: Capsule())
                        .foregroundStyle(Color(red: 0.06, green: 0.48, blue: 0.22))
                }
                Spacer()
                Button {
                    editingAnnotation = item
                } label: {
                    Image(systemName: "pencil")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("编辑批注内容与分类")

                Button {
                    store.toggleResolved(item)
                } label: {
                    Image(systemName: item.resolved ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(item.resolved ? .teal : .secondary)
                }
                .buttonStyle(.plain)
                .help(item.resolved ? "标为未解决" : "标为已解决")

                Button {
                    store.deleteAnnotation(item)
                } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("删除批注")
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(hasRevision ? "原句：「\(item.quote)」" : "「\(item.quote)」")
                    .font(.caption)
                    .strikethrough(hasRevision)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 5))

                if let rev = item.revisedTo, !rev.isEmpty {
                    Text("改为：「\(rev)」")
                        .font(.caption)
                        .foregroundStyle(Color(red: 0.05, green: 0.44, blue: 0.20))
                        .lineLimit(4)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
                }
            }

            Text(item.note)
                .font(.system(size: 13))
                .strikethrough(item.resolved && !hasRevision)
                .foregroundStyle(item.resolved ? .secondary : .primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(hasRevision ? Color.green.opacity(0.28) : Color.primary.opacity(0.08), lineWidth: 1))
        .onTapGesture {
            onJumpToEdit()
            store.locateAnnotation(item)
        }
        .contextMenu {
            Button("定位到原文") {
                onJumpToEdit()
                store.locateAnnotation(item)
            }
            Button("编辑批注…") {
                editingAnnotation = item
            }
            Button(item.resolved ? "标为未解决" : "标为已解决") {
                store.toggleResolved(item)
            }
            Divider()
            Button("删除批注", role: .destructive) {
                store.deleteAnnotation(item)
            }
        }
    }

    // Tab 2: Review Replies
    private var repliesPane: some View {
        VStack(spacing: 0) {
            if store.reviewReplies.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "text.bubble")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("本书暂无审稿意见").font(.callout.bold())
                    Text("通过 Gemini 或顶部「送审本章」获取的模型回信会自动出现在这里，方便边看边改。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 6) {
                    Picker("选择回信", selection: $selectedReplyID) {
                        ForEach(store.reviewReplies) { r in
                            Text("[\(r.kindLabel)] \(r.title)").tag(r.id)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: selectedReplyID) { loadSelectedReply() }

                    if let cur = store.reviewReplies.first(where: { $0.id == selectedReplyID }) {
                        HStack {
                            Text(cur.modified.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption2).foregroundStyle(.secondary)
                            Spacer()
                            Button("在访达中显示") {
                                NSWorkspace.shared.activateFileViewerSelecting([cur.url])
                            }
                            .font(.caption2)
                            .buttonStyle(.link)
                        }
                    }
                }
                .padding(10)

                Divider()

                ScrollView {
                    Text(replyContent)
                        .font(.system(size: 13))
                        .lineSpacing(5)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
            }
        }
    }

    // Tab 3: Cross-Document Reference (Other chapters / outlines)
    private var crossDocPane: some View {
        let bookDocs = store.books.first(where: { $0.name == store.activeDoc?.book })?.allDocs ?? []
        return VStack(spacing: 0) {
            if bookDocs.isEmpty {
                Text("当前书目下暂无其他可对照稿件。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 6) {
                    Picker("对照文件", selection: $selectedRefDocID) {
                        ForEach(bookDocs) { d in
                            Text("[\(d.category.rawValue)] \(d.title)").tag(d.id)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: selectedRefDocID) { loadSelectedRefDoc(from: bookDocs) }

                    HStack {
                        Text("只读对照，不影响左侧编辑")
                            .font(.caption2).foregroundStyle(.secondary)
                        Spacer()
                        if let cur = bookDocs.first(where: { $0.id == selectedRefDocID }), cur.id != store.activeDoc?.id {
                            Button("切到主编辑区") { store.requestOpen(cur) }
                                .font(.caption2)
                                .buttonStyle(.link)
                        }
                    }
                }
                .padding(10)

                Divider()

                ScrollView {
                    Text(refDocContent)
                        .font(.system(size: 13.5, design: store.useSerif ? .serif : .default))
                        .lineSpacing(6)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
            }
        }
    }

    private func syncDefaultReply() {
        if !store.reviewReplies.contains(where: { $0.id == selectedReplyID }) {
            selectedReplyID = store.reviewReplies.first?.id ?? ""
        }
        loadSelectedReply()
    }

    private func loadSelectedReply() {
        guard let cur = store.reviewReplies.first(where: { $0.id == selectedReplyID }) else {
            replyContent = ""; return
        }
        replyContent = (try? String(contentsOf: cur.url, encoding: .utf8)) ?? "无法读取回信内容。"
    }

    private func syncDefaultRefDoc() {
        let bookDocs = store.books.first(where: { $0.name == store.activeDoc?.book })?.allDocs ?? []
        if !bookDocs.contains(where: { $0.id == selectedRefDocID }) {
            let preferred = bookDocs.first(where: { $0.category == .outline })
                ?? bookDocs.first(where: { $0.id != store.activeDoc?.id })
                ?? bookDocs.first
            selectedRefDocID = preferred?.id ?? ""
        }
        loadSelectedRefDoc(from: bookDocs)
    }

    private func loadSelectedRefDoc(from docs: [ManuscriptDoc]) {
        guard let cur = docs.first(where: { $0.id == selectedRefDocID }) else {
            refDocContent = ""; return
        }
        refDocContent = (try? String(contentsOf: cur.url, encoding: .utf8)) ?? "无法读取文件内容。"
    }
}

// MARK: - Add Annotation Sheet

struct AddAnnotationSheet: View {
    let quote: String
    var onSave: (String, AnnotationTag) -> Void
    @Environment(\.dismiss) var dismiss
    @State private var note: String = ""
    @State private var tag: AnnotationTag = .style

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("添加划词批注").font(.title3.bold())

            Text("「\(quote.trimmingCharacters(in: .whitespacesAndNewlines))」")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(4)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))

            Picker("问题类型", selection: $tag) {
                ForEach(AnnotationTag.allCases) { t in
                    Text(t.rawValue).tag(t)
                }
            }
            .pickerStyle(.segmented)

            VStack(alignment: .leading, spacing: 6) {
                Text("批注 / 修改意见").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $note)
                    .font(.system(size: 14))
                    .frame(height: 96)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.gray.opacity(0.3)))
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存批注") {
                    onSave(note, tag)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 440)
    }
}

// MARK: - Edit Annotation Sheet

struct EditAnnotationSheet: View {
    let annotation: ChapterAnnotation
    var onSave: (String, AnnotationTag) -> Void
    @Environment(\.dismiss) var dismiss
    @State private var note: String
    @State private var tag: AnnotationTag

    init(annotation: ChapterAnnotation, onSave: @escaping (String, AnnotationTag) -> Void) {
        self.annotation = annotation
        self.onSave = onSave
        _note = State(initialValue: annotation.note)
        _tag = State(initialValue: annotation.tag)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("编辑批注").font(.title3.bold())

            Text("「\(annotation.quote)」")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))

            if let rev = annotation.revisedTo, !rev.isEmpty {
                Text("当前改为：「\(rev)」")
                    .font(.caption)
                    .foregroundStyle(Color(red: 0.05, green: 0.44, blue: 0.20))
                    .lineLimit(3)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
            }

            Picker("问题类型", selection: $tag) {
                ForEach(AnnotationTag.allCases) { t in
                    Text(t.rawValue).tag(t)
                }
            }
            .pickerStyle(.segmented)

            VStack(alignment: .leading, spacing: 6) {
                Text("批注 / 修改意见").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $note)
                    .font(.system(size: 14))
                    .frame(height: 96)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.gray.opacity(0.3)))
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存修改") {
                    onSave(note, tag)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 440)
    }
}

// MARK: - Submit Current Chapter Sheet

struct SubmitChapterSheet: View {
    @ObservedObject var store: EditorialStore
    @ObservedObject var desk: DeskModel
    @Environment(\.dismiss) var dismiss
    @State private var question: String = "请从剧情逻辑、人物动机、细节连续性与中文语感检查本章，指出硬伤与生硬表达。"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("送审当前章节").font(.title3.bold())

            if let doc = store.activeDoc {
                Text("《\(doc.book)》 · \(doc.title)（\(store.wordCount) 字）")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("审读重点（会一并发给模型）").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    let openCount = store.activeAnnotations.filter { !$0.resolved }.count
                    if openCount > 0 {
                        Button("附带 \(openCount) 条未解决批注") {
                            let md = store.copyUnresolvedAnnotationsMarkdown()
                            if !question.contains(md) {
                                question = question.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n" + md
                            }
                        }
                        .font(.caption)
                        .buttonStyle(.link)
                    }
                }
                TextEditor(text: $question)
                    .font(.system(size: 13.5))
                    .frame(height: 110)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.gray.opacity(0.3)))
            }

            if store.hasUnsavedChanges {
                Label("送审前会自动保存你当前的修改到原稿。", systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("确认送审") {
                    if store.submitCurrentForReview(question: question, desk: desk) {
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0.13, green: 0.33, blue: 0.29))
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 480)
    }
}
