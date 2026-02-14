import Foundation
import SQLite3
import SwiftUI

@main
struct AIMemoryBankApp: App {
    @StateObject private var storage = MemoryStore()

    var body: some Scene {
        WindowGroup("AI 메모리 뱅크") {
            ContentView()
                .environmentObject(storage)
                .frame(minWidth: 980, minHeight: 620)
        }
        .windowStyle(.titleBar)
    }
}

struct MemoryEntry: Identifiable, Hashable {
    let id: Int64
    let sourcePath: String
    let dateYMD: String
    let content: String
    let updatedAt: Int64
}

enum DBError: Error {
    case openFailed(String)
    case execFailed(String)
    case prepareFailed(String)
    case searchFailed(String)
}

final class SQLiteDatabase {
    private var handle: OpaquePointer?

    init(path: String) throws {
        if sqlite3_open(path, &handle) != SQLITE_OK {
            throw DBError.openFailed(lastErrorMessage)
        }
        try exec("PRAGMA journal_mode=WAL;")
        try exec("PRAGMA synchronous=NORMAL;")
        try setupSchema()
    }

    deinit {
        sqlite3_close(handle)
    }

    var lastErrorMessage: String {
        if let c = sqlite3_errmsg(handle) {
            return String(cString: c)
        }
        return "알 수 없는 SQLite 오류"
    }

    private func setupSchema() throws {
        try exec("""
            CREATE TABLE IF NOT EXISTS memory_entries(
                id INTEGER PRIMARY KEY,
                source_path TEXT UNIQUE,
                date_ymd TEXT,
                content TEXT,
                updated_at INTEGER
            );
            """)
        try exec("""
            CREATE VIRTUAL TABLE IF NOT EXISTS memory_entries_fts
            USING fts5(content, source_path UNINDEXED);
            """)
    }

    func exec(_ sql: String) throws {
        if sqlite3_exec(handle, sql, nil, nil, nil) != SQLITE_OK {
            throw DBError.execFailed(lastErrorMessage)
        }
    }

    func upsertEntry(sourcePath: String, dateYMD: String, content: String, updatedAt: Int64) throws {
        let sql = """
            INSERT INTO memory_entries (source_path, date_ymd, content, updated_at)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(source_path) DO UPDATE SET
                date_ymd = excluded.date_ymd,
                content = excluded.content,
                updated_at = excluded.updated_at;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DBError.prepareFailed(lastErrorMessage)
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, sourcePath, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, dateYMD, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, content, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 4, updatedAt)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DBError.execFailed(lastErrorMessage)
        }

        try syncFTS(sourcePath: sourcePath)
    }

    private func syncFTS(sourcePath: String) throws {
        let sql = """
            INSERT OR REPLACE INTO memory_entries_fts(rowid, content, source_path)
            SELECT id, content, source_path
            FROM memory_entries
            WHERE source_path = ?;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DBError.prepareFailed(lastErrorMessage)
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, sourcePath, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DBError.execFailed(lastErrorMessage)
        }
    }

    func fetchEntries(query: String) throws -> [MemoryEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSearch = !trimmed.isEmpty

        if !isSearch {
            return try fetchRecentEntries()
        }

        do {
            return try fetchEntriesByFTS(query: makeSafeFTSQuery(from: trimmed))
        } catch {
            do {
                return try fetchEntriesByLike(query: trimmed)
            } catch {
                throw DBError.searchFailed(lastErrorMessage)
            }
        }
    }

    private func makeSafeFTSQuery(from query: String) -> String {
        query
            .split(whereSeparator: \.isWhitespace)
            .map { token in
                let escaped = token.replacingOccurrences(of: "\"", with: "\"\"")
                return "\"\(escaped)\""
            }
            .joined(separator: " AND ")
    }

    private func fetchRecentEntries() throws -> [MemoryEntry] {
        try fetchEntries(
            sql: """
            SELECT id, source_path, date_ymd, content, updated_at
            FROM memory_entries
            ORDER BY updated_at DESC
            LIMIT 50;
            """,
            bindValue: nil
        )
    }

    private func fetchEntriesByFTS(query: String) throws -> [MemoryEntry] {
        try fetchEntries(
            sql: """
            SELECT m.id, m.source_path, m.date_ymd, m.content, m.updated_at
            FROM memory_entries m
            JOIN memory_entries_fts f ON f.rowid = m.id
            WHERE memory_entries_fts MATCH ?
            ORDER BY m.updated_at DESC
            LIMIT 50;
            """,
            bindValue: query
        )
    }

    private func fetchEntriesByLike(query: String) throws -> [MemoryEntry] {
        try fetchEntries(
            sql: """
            SELECT id, source_path, date_ymd, content, updated_at
            FROM memory_entries
            WHERE content LIKE ?
            ORDER BY updated_at DESC
            LIMIT 50;
            """,
            bindValue: "%\(query)%"
        )
    }

    private func fetchEntries(sql: String, bindValue: String?) throws -> [MemoryEntry] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DBError.prepareFailed(lastErrorMessage)
        }
        defer { sqlite3_finalize(stmt) }

        if let bindValue {
            sqlite3_bind_text(stmt, 1, bindValue, -1, SQLITE_TRANSIENT)
        }

        var rows: [MemoryEntry] = []
        while true {
            let stepResult = sqlite3_step(stmt)
            if stepResult == SQLITE_ROW {
                let id = sqlite3_column_int64(stmt, 0)
                let sourcePath = String(cString: sqlite3_column_text(stmt, 1))
                let dateYMD = String(cString: sqlite3_column_text(stmt, 2))
                let content = String(cString: sqlite3_column_text(stmt, 3))
                let updatedAt = sqlite3_column_int64(stmt, 4)
                rows.append(MemoryEntry(id: id, sourcePath: sourcePath, dateYMD: dateYMD, content: content, updatedAt: updatedAt))
                continue
            }

            if stepResult != SQLITE_DONE {
                throw DBError.execFailed(lastErrorMessage)
            }
            break
        }
        return rows
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

@MainActor
final class MemoryStore: ObservableObject {
    @Published var entries: [MemoryEntry] = []
    @Published var query = ""
    @Published var selectedEntryID: Int64?
    @Published var statusMessage = "대기"
    @Published var isIngesting = false
    @Published var isAppending = false

    let databaseURL: URL
    let primaryMemoryPath: String
    let dailyMemoryDirPath: String

    private var db: SQLiteDatabase?
    nonisolated private static let appendQueue = DispatchQueue(label: "ai-memory-bank.append.queue")

    init() {
        let fileManager = FileManager.default
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let appSupport = base.appendingPathComponent("AI 메모리 뱅크", isDirectory: true)
        try? fileManager.createDirectory(at: appSupport, withIntermediateDirectories: true)
        databaseURL = appSupport.appendingPathComponent("memory.sqlite")

        let env = ProcessInfo.processInfo.environment
        primaryMemoryPath = env["PRIMARY_MEMORY_FILE_PATH"] ?? "/Users/dolbot/.openclaw/workspace/MEMORY.md"
        dailyMemoryDirPath = env["DAILY_MEMORY_DIR_PATH"] ?? "/Users/dolbot/.openclaw/workspace/memory"

        do {
            db = try SQLiteDatabase(path: databaseURL.path)
            refreshEntries()
            statusMessage = "DB 준비됨"
        } catch {
            statusMessage = "DB 오류"
        }
    }

    var selectedEntry: MemoryEntry? {
        entries.first(where: { $0.id == selectedEntryID })
    }

    var currentDailyYMDKST: String {
        Self.todayYMDKST()
    }

    var currentDailyFilePath: String {
        URL(fileURLWithPath: dailyMemoryDirPath, isDirectory: true)
            .appendingPathComponent("\(currentDailyYMDKST).md")
            .path
    }

    func refreshEntries() {
        guard let db else { return }
        do {
            entries = try db.fetchEntries(query: query)
            if selectedEntryID == nil || !entries.contains(where: { $0.id == selectedEntryID }) {
                selectedEntryID = entries.first?.id
            }
        } catch {
            if let dbError = error as? DBError, case .searchFailed = dbError {
                statusMessage = "검색 오류"
            } else {
                statusMessage = "조회 실패"
            }
        }
    }

    func ingest() {
        guard db != nil else { return }
        guard !isIngesting else { return }

        isIngesting = true
        statusMessage = "가져오는 중..."

        let files = markdownFilesToIngest()
        let dbPath = databaseURL.path
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Self.ingestFiles(files, dbPath: dbPath)
            }.value
            self.isIngesting = false
            if case .success(let count) = result {
                self.refreshEntries()
                self.statusMessage = "가져오기 \(count)개"
            } else {
                self.statusMessage = "가져오기 실패"
            }
        }
    }

    func appendDailyRecord(text: String, completion: @escaping (Bool) -> Void) {
        guard db != nil else {
            statusMessage = "DB 없음"
            completion(false)
            return
        }
        guard !isAppending else {
            completion(false)
            return
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            statusMessage = "내용 없음"
            completion(false)
            return
        }

        isAppending = true
        statusMessage = "기록 중..."

        let dailyMemoryDirPath = self.dailyMemoryDirPath
        let dbPath = databaseURL.path
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Self.appendDailyRecordLocked(
                    text: trimmed,
                    dailyMemoryDirPath: dailyMemoryDirPath,
                    dbPath: dbPath
                )
            }.value
            self.isAppending = false
            switch result {
            case .success(let filePath):
                self.refreshEntries()
                self.selectedEntryID = self.entries.first(where: { $0.sourcePath == filePath })?.id
                self.statusMessage = "기록 완료"
                completion(true)
            case .failure:
                self.statusMessage = "기록 실패"
                completion(false)
            }
        }
    }

    nonisolated private static func ingestFiles(_ files: [URL], dbPath: String) -> Result<Int, Error> {
        do {
            let db = try SQLiteDatabase(path: dbPath)
            var ingested = 0

            for fileURL in files {
                guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else {
                    continue
                }
                let dateYMD = inferDateYMD(from: fileURL)
                let updatedAt = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?
                    .timeIntervalSince1970 ?? Date().timeIntervalSince1970

                try db.upsertEntry(
                    sourcePath: fileURL.path,
                    dateYMD: dateYMD,
                    content: content,
                    updatedAt: Int64(updatedAt)
                )
                ingested += 1
            }
            return .success(ingested)
        } catch {
            return .failure(error)
        }
    }

    nonisolated private static func appendDailyRecordLocked(text: String, dailyMemoryDirPath: String, dbPath: String) -> Result<String, Error> {
        appendQueue.sync {
            do {
                let fileManager = FileManager.default
                let ymd = todayYMDKST()
                let dailyDir = URL(fileURLWithPath: dailyMemoryDirPath, isDirectory: true)
                let dailyFile = dailyDir.appendingPathComponent("\(ymd).md")

                try fileManager.createDirectory(at: dailyDir, withIntermediateDirectories: true)
                if !fileManager.fileExists(atPath: dailyFile.path) {
                    let header = "# \(ymd)\n\n"
                    try header.write(to: dailyFile, atomically: true, encoding: .utf8)
                }

                let current = (try? String(contentsOf: dailyFile, encoding: .utf8)) ?? ""
                let prefix: String
                if current.isEmpty || current.hasSuffix("\n\n") {
                    prefix = ""
                } else if current.hasSuffix("\n") {
                    prefix = "\n"
                } else {
                    prefix = "\n\n"
                }
                let appendBlock = "\(prefix)\(text)\n\n"

                if let handle = try? FileHandle(forWritingTo: dailyFile) {
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    if let data = appendBlock.data(using: .utf8) {
                        try handle.write(contentsOf: data)
                    }
                } else {
                    try (current + appendBlock).write(to: dailyFile, atomically: true, encoding: .utf8)
                }

                let content = (try? String(contentsOf: dailyFile, encoding: .utf8)) ?? ""
                let updatedAt = (try? dailyFile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?
                    .timeIntervalSince1970 ?? Date().timeIntervalSince1970

                let db = try SQLiteDatabase(path: dbPath)
                try db.upsertEntry(
                    sourcePath: dailyFile.path,
                    dateYMD: ymd,
                    content: content,
                    updatedAt: Int64(updatedAt)
                )

                return .success(dailyFile.path)
            } catch {
                return .failure(error)
            }
        }
    }

    private func markdownFilesToIngest() -> [URL] {
        var urls: [URL] = []
        let fileManager = FileManager.default

        let primary = URL(fileURLWithPath: primaryMemoryPath)
        if fileManager.fileExists(atPath: primary.path) {
            urls.append(primary)
        }

        let dailyDir = URL(fileURLWithPath: dailyMemoryDirPath, isDirectory: true)
        if let enumerator = fileManager.enumerator(
            at: dailyDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let file as URL in enumerator {
                guard file.pathExtension.lowercased() == "md" else { continue }
                let isRegular = (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
                if isRegular {
                    urls.append(file)
                }
            }
        }

        return urls
    }

    nonisolated private static func inferDateYMD(from fileURL: URL) -> String {
        let name = fileURL.lastPathComponent
        let pattern = #"^(\d{4}-\d{2}-\d{2})\.md$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return "" }
        let range = NSRange(location: 0, length: name.utf16.count)
        guard let match = regex.firstMatch(in: name, options: [], range: range) else { return "" }
        guard let dateRange = Range(match.range(at: 1), in: name) else { return "" }
        return String(name[dateRange])
    }

    nonisolated private static func todayYMDKST() -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Seoul")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }
}

struct AnimatedCyberBackground: View {
    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let x1 = 0.2 + 0.18 * sin(t * 0.22)
            let y1 = 0.25 + 0.12 * cos(t * 0.18)
            let x2 = 0.78 + 0.14 * cos(t * 0.17)
            let y2 = 0.7 + 0.12 * sin(t * 0.21)

            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.02, green: 0.03, blue: 0.07),
                        Color(red: 0.00, green: 0.12, blue: 0.17),
                        Color(red: 0.11, green: 0.02, blue: 0.16)
                    ],
                    startPoint: UnitPoint(x: x1, y: y1),
                    endPoint: UnitPoint(x: x2, y: y2)
                )
                RadialGradient(
                    colors: [Color.cyan.opacity(0.32), .clear],
                    center: UnitPoint(x: x1, y: y2),
                    startRadius: 20,
                    endRadius: 480
                )
                RadialGradient(
                    colors: [Color.pink.opacity(0.26), .clear],
                    center: UnitPoint(x: x2, y: y1),
                    startRadius: 30,
                    endRadius: 500
                )
            }
            .ignoresSafeArea()
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var storage: MemoryStore
    @State private var isAppendSheetPresented = false
    @State private var appendText = ""

    var body: some View {
        ZStack {
            AnimatedCyberBackground()

            HStack(spacing: 12) {
                sidebar
                mainPanel
            }
            .padding(18)
        }
        .onChange(of: storage.query) { _ in
            storage.refreshEntries()
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("메모리")
                .font(.system(size: 23, weight: .bold, design: .rounded))
                .foregroundStyle(.cyan)
                .shadow(color: .cyan.opacity(0.8), radius: 10)

            List(selection: $storage.selectedEntryID) {
                ForEach(storage.entries) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title(for: entry))
                            .foregroundStyle(.white.opacity(0.95))
                            .lineLimit(1)
                        Text(entry.dateYMD.isEmpty ? "날짜 없음" : entry.dateYMD)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.cyan.opacity(0.85))
                    }
                    .padding(.vertical, 4)
                    .tag(entry.id)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .background(Color.clear)
        }
        .padding(16)
        .frame(width: 290)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.black.opacity(0.3))
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(
                            LinearGradient(colors: [.cyan.opacity(0.8), Color.pink.opacity(0.8)], startPoint: .topLeading, endPoint: .bottomTrailing),
                            lineWidth: 1.4
                        )
                )
                .shadow(color: .cyan.opacity(0.3), radius: 16)
        )
    }

    private var mainPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.cyan)
                    TextField("메모리 검색", text: $storage.query)
                        .textFieldStyle(.plain)
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.black.opacity(0.42))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.pink.opacity(0.8), lineWidth: 1.2))
                        .shadow(color: Color.pink.opacity(0.35), radius: 10)
                )

                if storage.isIngesting {
                    Text("가져오는 중...")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(.cyan.opacity(0.95))
                } else if storage.isAppending {
                    Text("기록 중...")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(.pink.opacity(0.95))
                }

                Button("가져오기") {
                    storage.ingest()
                }
                .buttonStyle(CyberButtonStyle())
                .disabled(storage.isIngesting || storage.isAppending)

                Button("기록") {
                    isAppendSheetPresented = true
                }
                .buttonStyle(CyberButtonStyle())
                .disabled(storage.isIngesting || storage.isAppending)
            }

            VStack(alignment: .leading, spacing: 10) {
                Text(storage.selectedEntry.map(title(for:)) ?? "메모리를 선택하세요")
                    .font(.system(size: 25, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)

                ScrollView {
                    Text(storage.selectedEntry?.content ?? "선택한 메모리 내용이 여기에 표시됩니다.")
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .foregroundStyle(.white.opacity(0.9))
                        .textSelection(.enabled)
                }

                Text("상태: \(storage.statusMessage)")
                    .font(.system(size: 12, weight: .regular, design: .monospaced))
                    .foregroundStyle(.cyan.opacity(0.9))

                Text("DB: \(storage.databaseURL.path)")
                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.65))
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color.black.opacity(0.3))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16)
                            .stroke(
                                LinearGradient(colors: [.cyan.opacity(0.7), Color.pink.opacity(0.75)], startPoint: .topLeading, endPoint: .bottomTrailing),
                                lineWidth: 1.5
                            )
                    )
                    .shadow(color: .pink.opacity(0.25), radius: 18)
            )
        }
        .padding(16)
        .sheet(isPresented: $isAppendSheetPresented) {
            AppendRecordSheet(
                text: $appendText,
                targetFilePath: storage.currentDailyFilePath,
                kstDate: storage.currentDailyYMDKST,
                isSubmitting: storage.isAppending || storage.isIngesting,
                onCancel: {
                    appendText = ""
                    isAppendSheetPresented = false
                },
                onSubmit: {
                    storage.appendDailyRecord(text: appendText) { didSucceed in
                        if didSucceed {
                            appendText = ""
                            isAppendSheetPresented = false
                        }
                    }
                }
            )
        }
    }

    private func title(for entry: MemoryEntry) -> String {
        URL(fileURLWithPath: entry.sourcePath).lastPathComponent
    }
}

struct AppendRecordSheet: View {
    @Binding var text: String
    let targetFilePath: String
    let kstDate: String
    let isSubmitting: Bool
    let onCancel: () -> Void
    let onSubmit: () -> Void

    private let placeholder = """
- 오늘 한 일
- 배운 점
- 문제/이슈
- 아이디어
- 내일 할 일
"""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("기록 추가")
                .font(.system(size: 21, weight: .bold, design: .rounded))
                .foregroundStyle(.cyan)

            Text("대상: \(targetFilePath)")
                .font(.system(size: 11, weight: .regular, design: .monospaced))
                .foregroundStyle(.white.opacity(0.72))
                .lineLimit(1)

            Text("KST 날짜: \(kstDate)")
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(.cyan.opacity(0.95))

            ZStack(alignment: .topLeading) {
                TextEditor(text: $text)
                    .scrollContentBackground(.hidden)
                    .foregroundStyle(.white.opacity(0.95))
                    .font(.system(size: 13, weight: .regular, design: .monospaced))
                    .padding(8)
                    .background(Color.black.opacity(0.38))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Color.pink.opacity(0.75), lineWidth: 1.2)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 12))

                if text.isEmpty {
                    Text(placeholder)
                        .font(.system(size: 13, weight: .regular, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.35))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 16)
                        .allowsHitTesting(false)
                }
            }

            HStack {
                Spacer()
                Button("취소", action: onCancel)
                    .buttonStyle(CyberButtonStyle())
                    .disabled(isSubmitting)
                Button("기록 실행", action: onSubmit)
                    .buttonStyle(PrimaryCyberButtonStyle())
                    .disabled(isSubmitting)
            }
        }
        .padding(18)
        .frame(minWidth: 640, minHeight: 420)
        .background(
            LinearGradient(
                colors: [
                    Color(red: 0.02, green: 0.03, blue: 0.09),
                    Color(red: 0.00, green: 0.13, blue: 0.18),
                    Color(red: 0.10, green: 0.02, blue: 0.16)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
    }
}

struct CyberButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.black.opacity(configuration.isPressed ? 0.65 : 0.5))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.cyan.opacity(0.9), lineWidth: 1.2))
                    .shadow(color: .cyan.opacity(configuration.isPressed ? 0.25 : 0.55), radius: configuration.isPressed ? 4 : 12)
            )
    }
}

struct PrimaryCyberButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .heavy, design: .rounded))
            .foregroundStyle(.white)
            .padding(.horizontal, 18)
            .padding(.vertical, 11)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(
                        LinearGradient(
                            colors: configuration.isPressed
                                ? [Color.cyan.opacity(0.55), Color.pink.opacity(0.45)]
                                : [Color.cyan.opacity(0.85), Color.pink.opacity(0.7)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.white.opacity(0.75), lineWidth: 1.1)
                    )
                    .shadow(color: Color.cyan.opacity(configuration.isPressed ? 0.25 : 0.6), radius: configuration.isPressed ? 4 : 12)
            )
    }
}
