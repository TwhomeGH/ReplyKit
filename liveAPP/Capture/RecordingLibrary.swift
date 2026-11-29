#if os(iOS)
import Foundation
import SwiftUI
import AVKit
import Photos

@MainActor final class RecordingLibrary: ObservableObject {
    static let shared = RecordingLibrary()
    @Published private(set) var recordings: [LocalRecording] = []
    @Published var errorMessage: String?
    /// 正在合併的群組；跨視窗共用，用於禁止重複合併或刪除來源。
    @Published private(set) var mergingGroups: Set<UUID> = []

    /// 合併工作取得群組鎖；沒有可重入的同群組匯出。
    func beginMerge(_ group: UUID) -> Bool {
        mergingGroups.insert(group).inserted
    }

    /// 匯出完成或失敗時解除群組鎖。
    func endMerge(_ group: UUID) { mergingGroups.remove(group) }

    /// 將新產物關聯到來源群組，不修改原始片段。
    func identifyMerged(_ id: UUID, group: UUID) throws {
        guard let index = recordings.firstIndex(where: { $0.id == id }) else { return }
        recordings[index].mergedFromGroup = group
        try persist(recordings[index])
    }
    private let directory: URL
    /// 舊庫搬移失敗仍可讀；每筆錄影保留真正的位置，避免分享指向不存在的新路徑。
    private var itemDirectories: [UUID: URL] = [:]
    init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ScreenRecordings", isDirectory: true)
        let sources: [URL]
        if directory == nil {
            let legacy = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("ScreenRecordings", isDirectory: true)
            let result = RecordingStorageMigration.migrate(legacy: legacy, destination: self.directory)
            sources = result.readableDirectories
            errorMessage = result.warning
            if result.warning != nil {
                sendlog(title: "錄影搬移", message: "部分舊錄影尚未搬至 Documents；原檔保留，請查看本地錄影頁。")
            }
        } else { sources = [self.directory] }
        do {
            try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        } catch { errorMessage = "無法建立共享錄影目錄，舊錄影仍嘗試讀取。" }
        for source in sources { loadRecordings(from: source) }
        recordings.sort { $0.created > $1.created }
    }

    /// 各目錄分別讀取；其中一處失敗不能阻止其他舊錄影的分享與恢復。
    private func loadRecordings(from source: URL) {
        do {
            for url in try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
                where url.pathExtension == "json" {
                do {
                    var item = try JSONDecoder().decode(LocalRecording.self, from: Data(contentsOf: url))
                    guard url.deletingPathExtension().lastPathComponent == item.id.uuidString else { continue }
                    guard itemDirectories[item.id] == nil else {
                        errorMessage = "發現重複錄影識別碼，原檔均已保留，請從檔案檢查新舊目錄。"
                        continue
                    }
                    itemDirectories[item.id] = source
                    item.recoverAfterRelaunch()
                    recordings.append(item)
                    try persist(item)
                } catch { errorMessage = "部分錄影紀錄無法讀取，原檔案仍保留。" }
            }
        } catch { errorMessage = "部分錄影目錄無法開啟，原檔案仍保留。" }
    }

    func fileURL(for id: UUID) -> URL { (itemDirectories[id] ?? directory).appendingPathComponent(id.uuidString).appendingPathExtension("mp4") }
    private func manifestURL(_ id: UUID) -> URL { (itemDirectories[id] ?? directory).appendingPathComponent(id.uuidString).appendingPathExtension("json") }
    private func persist(_ item: LocalRecording) throws {
        try JSONEncoder().encode(item).write(to: manifestURL(item.id), options: .atomic)
    }
    func identifySegment(_ id: UUID, group: UUID, number: Int) {
        guard let index = recordings.firstIndex(where: { $0.id == id }) else { return }
        recordings[index].segmentGroup = group
        recordings[index].segmentNumber = number
        do { try persist(recordings[index]) }
        catch { errorMessage = "片段索引無法保存。" }
    }
    /// 標記片段有影片缺口；合併前可據此避免自動產出凍結影片。
    func markQualityIssue(_ id: UUID, issue: String) {
        guard let index = recordings.firstIndex(where: { $0.id == id }) else { return }
        recordings[index].qualityIssue = issue
        do { try persist(recordings[index]) }
        catch { errorMessage = "錄影品質警告無法保存。" }
    }

    /// 寫入此片段與 App 擷取時間軸的對照；manifest JSON 就是 sidecar。
    /// sourceStartPTS 是本段第一個 video PTS，fileStartPTS 正常為 0。
    func recordSourceRange(_ id: UUID, sourceStartPTS: Double?, sourceEndPTS: Double?,
                           sourceAudioStartPTS: Double? = nil, writeToDisk: Bool = true) {
        guard let index = recordings.firstIndex(where: { $0.id == id }) else { return }
        var item = recordings[index]
        if let sourceStartPTS, item.sourceStartPTS == nil {
            item.sourceStartPTS = sourceStartPTS
            item.fileStartPTS = item.fileStartPTS ?? 0
        }
        if let sourceAudioStartPTS, item.sourceAudioStartPTS == nil {
            item.sourceAudioStartPTS = sourceAudioStartPTS
        }
        if let sourceEndPTS, sourceEndPTS.isFinite {
            item.sourceEndPTS = max(item.sourceEndPTS ?? sourceEndPTS, sourceEndPTS)
        }
        recordings[index] = item
        // 進度更新只留在記憶體；phase 轉換時才落盤，避免每秒寫 manifest。
        guard writeToDisk else { return }
        do { try persist(item) }
        catch { errorMessage = "錄影時間軸無法保存。" }
    }

    /// 只允許使用者驗證中斷片段；可讀到有效影像才開放播放與匯出。
    func recover(_ item: LocalRecording) async throws {
        guard item.phase == .interrupted else { return }
        let file = fileURL(for: item.id)
        let asset = AVURLAsset(url: file)
        let duration = try await asset.load(.duration)
        guard try await asset.load(.isPlayable), duration.seconds.isFinite, duration.seconds > 0,
              !(try await asset.loadTracks(withMediaType: .video)).isEmpty else {
            throw NSError(domain: "RecordingRecovery", code: 1, userInfo: [NSLocalizedDescriptionKey: "沒有可播放的完整片段，原檔保留。"])
        }
        guard let index = recordings.firstIndex(where: { $0.id == item.id }), recordings[index].phase == .interrupted else { return }
        var recovered = recordings[index]
        recovered.markRecovered(duration: duration.seconds, bytes: Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0))
        try persist(recovered)
        recordings[index] = recovered
    }
    func create() throws -> LocalRecording {
        let item = LocalRecording(id: UUID(), created: Date())
        try persist(item)
        recordings.insert(item, at: 0)
        return item
    }
    func update(_ id: UUID, phase: RecordingPhase? = nil, duration: Double, bytes: Int64, message: String? = nil) {
        guard let index = recordings.firstIndex(where: { $0.id == id }), !recordings[index].phase.isTerminal else { return }
        var item = recordings[index]
        if let phase, !item.transition(to: phase) { return }
        item.duration = duration.isFinite ? max(0, duration) : 0
        item.bytes = max(0, bytes)
        item.message = message
        recordings[index] = item
        // 每秒的大小與時間只更新畫面，狀態轉移才落盤。
        if phase != nil {
            do { try persist(item) }
            catch { errorMessage = "錄影狀態無法儲存；請保留原檔並確認儲存空間。" }
        }
    }
    /// 原始大小只設定一次；進度不落盤，開始與完成時才保存。
    func compressionProgress(_ id: UUID, original: Int64? = nil, output: Int64? = nil, completed: Bool = false) {
        guard let index = recordings.firstIndex(where: { $0.id == id }), !recordings[index].phase.isTerminal else { return }
        if let original, recordings[index].originalBytes == nil { recordings[index].originalBytes = max(0, original) }
        recordings[index].compressedBytes = output.map { max(0, $0) }
        recordings[index].compressionCompleted = completed
        if original != nil || completed {
            do { try persist(recordings[index]) }
            catch { errorMessage = "壓縮容量資訊無法儲存。" }
        }
    }
    func delete(_ item: LocalRecording) throws {
        guard item.phase.isTerminal else { return }
        if let group = item.segmentGroup ?? item.mergedFromGroup, mergingGroups.contains(group) {
            throw NSError(domain: "RecordingMerge", code: 1, userInfo: [NSLocalizedDescriptionKey: "此群組正在合併，請完成後再刪除。"])
        }
        let file = fileURL(for: item.id)
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        try FileManager.default.removeItem(at: manifestURL(item.id))
        recordings.removeAll { $0.id == item.id }
    }
    func saveToPhotos(_ item: LocalRecording) async throws {
        guard item.phase == .ready else { return }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NSError(domain: "LocalRecording", code: 1, userInfo: [NSLocalizedDescriptionKey: "請允許加入照片，或使用分享匯出影片。"])
        }
        let url = fileURL(for: item.id)
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
        }
    }
}

@MainActor struct RecordingLibraryView: View {
    @ObservedObject private var library = RecordingLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var playing: LocalRecording?
    @State private var details: LocalRecording?
    @State private var analyzing: LocalRecording?
    @State private var deleting: LocalRecording?
    @State private var saving: UUID?
    @State private var message: String?
    /// 以群組彙整；單檔維持獨立項目，合併產物顯示於原群組內。
    private var groups: [RecordingGroup] { RecordingGroup.make(library.recordings) }

    @ViewBuilder
    private func recordingRow(_ item: LocalRecording) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(item.created.formatted(date: .abbreviated, time: .standard))
            if item.mergedFromGroup != nil {
                Text("整場合併影片（原片段保留）").font(.caption)
                Text(item.id.uuidString).font(.caption2.monospaced()).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if let number = item.segmentNumber { Text("分段錄影 \(item.segmentGroup?.uuidString.prefix(8) ?? "") · 第 \(number) 段").font(.caption) }
            if item.phase == .interrupted {
                Button("驗證並恢復可播放部分") {
                    Task {
                        do { try await library.recover(item) }
                        catch { message = error.localizedDescription }
                    }
                }.buttonStyle(.borderless)
            }
            Text("\(item.phase.title) · \(Int(item.duration)) 秒")
                .font(.caption)
            Text(item.sizeSummary).font(.caption).foregroundStyle(.secondary)
            if let error = item.message { Text(error).font(.caption).foregroundStyle(.secondary) }
            if item.phase == .ready {
                HStack {
                    Button(AppLanguage.localized("recording.details")) { details = item }
                    Button(AppLanguage.localized("recording.analyze")) { analyzing = item }
                }.buttonStyle(.borderless)
                HStack {
                    Button("播放") { playing = item }
                        .disabled(library.mergingGroups.contains(item.segmentGroup ?? item.mergedFromGroup ?? item.id))
                    ShareLink("分享／匯出", item: library.fileURL(for: item.id))
                    Button(saving == item.id ? "儲存中…" : "存入照片") {
                        saving = item.id
                        Task {
                            do { try await library.saveToPhotos(item); message = "已存入照片。" }
                            catch { message = error.localizedDescription }
                            saving = nil
                        }
                    }.disabled(saving != nil)
                }.buttonStyle(.borderless)
            }
            if item.phase.isTerminal {
                Button("刪除", role: .destructive) { deleting = item }
                    .buttonStyle(.borderless).disabled(saving != nil || library.mergingGroups.contains(item.segmentGroup ?? item.mergedFromGroup ?? item.id))
            }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Text("檔案位置：我的 iPhone／iPad → 松鼠推流 → ScreenRecordings。分段影片與 JSON 索引請一起保留；刪除 App 前先複製到其他位置。")
                    .font(.footnote).foregroundStyle(.secondary)
                if library.recordings.isEmpty { Text("尚無本地錄影") }
                if let error = library.errorMessage { Text(error).foregroundStyle(.red) }
                ForEach(groups) { group in
                    if group.isSegmented {
                        DisclosureGroup {
                            ForEach(group.items) { item in recordingRow(item) }
                            Button(library.mergingGroups.contains(group.id) ? "合併中…" : "合併整場錄影") {
                                // 合併會大量讀取原始片段；先關閉播放器，避免同時解碼／讀取造成卡住。
                                playing = nil
                                Task {
                                    do { _ = try await library.merge(group: group.id); message = "合併完成，原片段已保留。" }
                                    catch { message = error.localizedDescription }
                                }
                            }
                            .disabled(library.mergingGroups.contains(group.id) || !group.canMerge)
                            .buttonStyle(.borderless)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(group.created.formatted(date: .abbreviated, time: .standard))
                                Text("\(group.segmentCount) 段 · \(Int(group.duration)) 秒 · \(String(format: "%.1f", Double(group.bytes) / 1_000_000)) MB")
                                    .font(.caption)
                                Text(group.statusText)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        ForEach(group.items) { item in recordingRow(item) }
                    }
                }
            }
            .navigationTitle("本地錄影")
            .toolbar { Button("完成") { dismiss() }.disabled(saving != nil) }
            .sheet(item: $details) { item in
                RecordingDetailsView(url: library.fileURL(for: item.id))
            }
            .sheet(item: $analyzing) { item in
                NavigationStack {
                    VideoBitrateView(initialURL: library.fileURL(for: item.id))
                        .toolbar { Button(AppLanguage.localized("logs.close")) { analyzing = nil } }
                }
            }
            .sheet(item: $playing) { item in RecordingPlayerView(url: library.fileURL(for: item.id)) }
            .alert("本地錄影", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("好") { message = nil }
            } message: { Text(message ?? "") }
            .confirmationDialog("刪除此錄影與紀錄？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
                Button("刪除", role: .destructive) {
                    if let item = deleting {
                        do { try library.delete(item) } catch { message = "無法刪除錄影，請稍後再試。" }
                    }
                    deleting = nil
                }
            }
        }.interactiveDismissDisabled(saving != nil)
    }
}

@MainActor private struct RecordingPlayerView: View {
    @State private var player: AVPlayer
    init(url: URL) { _player = State(initialValue: AVPlayer(url: url)) }
    var body: some View { VideoPlayer(player: player).onDisappear { player.pause() } }
}
#endif
