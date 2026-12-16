import AppKit
import Foundation
import UserNotifications

@MainActor
class DownloadManager: ObservableObject {
    @Published var jobs: [DownloadJob] = []
    @Published var pendingURL: String = ""
    @Published var currentInfo: VideoInfo?
    @Published var playlistEntries: [PlaylistEntry] = []
    @Published var isPlaylist = false
    @Published var isFetching = false
    @Published var errorMessage: String?

    private let maxConcurrent = 3

    func fetchInfo(url: String, cookieBrowser: String) async {
        isFetching = true
        errorMessage = nil
        currentInfo = nil
        playlistEntries = []
        isPlaylist = false

        do {
            if YTDLPService.isPlaylistOnlyLink(url) {
                let entries = try await YTDLPService.shared.fetchPlaylist(url: url, cookieBrowser: cookieBrowser)
                if entries.count > 1 {
                    playlistEntries = entries
                    isPlaylist = true
                    isFetching = false
                    return
                }
            }
            let info = try await YTDLPService.shared.fetchInfo(url: url, cookieBrowser: cookieBrowser)
            currentInfo = info
        } catch {
            errorMessage = error.localizedDescription
        }
        isFetching = false
    }

    func startDownload(
        url: String,
        title: String = "",
        thumbnail: String = "",
        format: DownloadFormat,
        quality: VideoQuality,
        cookieBrowser: String,
        downloadDir: String,
        allowDuplicate: Bool = false
    ) {
        let job = DownloadJob(url: url, title: title, thumbnail: thumbnail)
        jobs.insert(job, at: 0)

        if !allowDuplicate, let existing = HistoryStore.shared.existingDownload(for: url) {
            job.status = .error
            job.error = "Already downloaded: \((existing as NSString).lastPathComponent). Skipped."
            return
        }

        let saved = SavedJob(id: job.id, url: url, title: title, thumbnail: thumbnail,
                             format: format.rawValue, quality: quality.rawValue,
                             cookieBrowser: cookieBrowser, downloadDir: downloadDir)
        SavedQueue.add(saved)

        Task { [weak self] in
            await YTDLPService.shared.startDownload(
                job: job, format: format, quality: quality,
                cookieBrowser: cookieBrowser, downloadDir: downloadDir
            )
            SavedQueue.remove(id: job.id)

            guard let self, job.status == .done else { return }
            await self.finishAudio(job: job, format: format)
            self.recordCompletedDownload(job: job, format: format)
        }
    }

    /// Re-start downloads that were still queued or running when the app last quit.
    private var didResume = false
    func resumeSavedQueue() {
        guard !didResume else { return }
        didResume = true
        for saved in SavedQueue.load() {
            SavedQueue.remove(id: saved.id)
            guard let format = DownloadFormat(rawValue: saved.format),
                  let quality = VideoQuality(rawValue: saved.quality) else { continue }
            startDownload(url: saved.url, title: saved.title, thumbnail: saved.thumbnail,
                          format: format, quality: quality,
                          cookieBrowser: saved.cookieBrowser, downloadDir: saved.downloadDir)
        }
    }

    /// MP3 only: rewrite tags as ID3v2.4, then optionally identify the song by its audio.
    private func finishAudio(job: DownloadJob, format: DownloadFormat) async {
        guard format == .mp3, !job.filename.isEmpty else { return }
        job.note = "Finishing tags..."
        let path = job.filename
        let options = YTDLPService.loadTagOptions()
        let wantID = options.identifyAudio
        let noGenre = YTDLPService.sanitizeGenre(options.genre).isEmpty
        let (upgraded, result) = await Task.detached(priority: .utility) { () -> (Bool, IdentifyResult?) in
            let ok = YTDLPService.upgradeToID3v24(path: path, clearGenre: noGenre)
            return (ok, wantID ? YTDLPService.identifyByAudio(path: path) : nil)
        }.value
        var notes: [String] = []
        if !upgraded { notes.append("Tags left as ID3v2.3") }
        if let r = result {
            switch r.status {
            case "CONFIRMED": notes.append("Identified: \(r.artist) - \(r.title)")
            case "REVIEW": notes.append("Needs review: audio says \(r.artist) - \(r.title)")
            case "NOT IDENTIFIED": notes.append("Not identified by audio (see review.csv)")
            case "UNAVAILABLE": notes.append("Audio lookup skipped: install uv (brew install uv)")
            default: notes.append("Audio lookup failed, tags unchanged")
            }
        }
        job.note = notes.joined(separator: ". ")
    }

    func startPlaylistDownload(
        entries: [PlaylistEntry],
        format: DownloadFormat,
        quality: VideoQuality,
        cookieBrowser: String,
        downloadDir: String
    ) {
        let selected = entries.filter { $0.selected }
        guard !selected.isEmpty else { return }

        // Single task processes the entire queue sequentially,
        // waiting for an open slot before launching each download.
        Task {
            for entry in selected {
                // Wait for a slot to open (single poller, not N)
                while activeCount >= maxConcurrent {
                    try? await Task.sleep(for: .seconds(1))
                }
                let url = entry.url.hasPrefix("http") ? entry.url : "https://www.youtube.com/watch?v=\(entry.url)"
                startDownload(
                    url: url, title: entry.title,
                    format: format, quality: quality,
                    cookieBrowser: cookieBrowser, downloadDir: downloadDir
                )
            }
        }
    }

    func cancelJob(_ job: DownloadJob) {
        if let process = job.process, process.isRunning {
            process.interrupt()  // SIGINT -- yt-dlp handles gracefully and cleans up children
            // Force kill after 5 seconds if yt-dlp doesn't exit
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        job.status = .cancelled
        job.error = "Cancelled"
        job.process = nil
        SavedQueue.remove(id: job.id)
    }

    func pruneFinishedJobs(keepLast n: Int = 50) {
        let finished = jobs.filter { $0.status == .done || $0.status == .error || $0.status == .cancelled }
        if finished.count > n {
            let toRemove = Set(finished.dropFirst(n).map(\.id))
            jobs.removeAll { toRemove.contains($0.id) }
        }
    }

    func revealInFinder(_ job: DownloadJob) {
        guard !job.filename.isEmpty else { return }
        let url = URL(fileURLWithPath: job.filename)
        if FileManager.default.fileExists(atPath: job.filename) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }

    func openDownloadFolder(path: String) {
        let dir = path.isEmpty
            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/Grabby")
            : URL(fileURLWithPath: path)
        NSWorkspace.shared.open(dir)
    }

    func reset() {
        currentInfo = nil
        playlistEntries = []
        isPlaylist = false
        errorMessage = nil
        pendingURL = ""
    }

    private func sendNotification(title: String) {
        let content = UNMutableNotificationContent()
        content.title = "Grabby"
        content.body = "Downloaded: \(title)"
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    private func recordCompletedDownload(job: DownloadJob, format: DownloadFormat) {
        sendNotification(title: job.title.isEmpty ? "Download Complete" : job.title)

        let filesize: Int64
        if let attrs = try? FileManager.default.attributesOfItem(atPath: job.filename),
           let size = attrs[.size] as? Int64 {
            filesize = size
        } else {
            filesize = 0
        }

        HistoryStore.shared.add(
            url: job.url, title: job.title.isEmpty ? (job.filename as NSString).lastPathComponent : job.title,
            filename: job.filename, format: format.rawValue,
            duration: 0, filesize: filesize, thumbnail: job.thumbnail
        )
    }

    var activeCount: Int {
        jobs.filter { $0.status == .downloading || $0.status == .queued }.count
    }
}


// MARK: - Queue that survives quitting the app

struct SavedJob: Codable {
    let id: String
    let url: String
    let title: String
    let thumbnail: String
    let format: String
    let quality: String
    let cookieBrowser: String
    let downloadDir: String
}

enum SavedQueue {
    private static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Grabby/queue.json")
    }
    private static let lock = NSLock()

    static func load() -> [SavedJob] {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([SavedJob].self, from: data)) ?? []
    }

    private static func write(_ jobs: [SavedJob]) {
        if let data = try? JSONEncoder().encode(jobs) { try? data.write(to: fileURL, options: .atomic) }
    }

    static func add(_ job: SavedJob) {
        lock.lock(); defer { lock.unlock() }
        var jobs = (try? JSONDecoder().decode([SavedJob].self, from: (try? Data(contentsOf: fileURL)) ?? Data())) ?? []
        jobs.removeAll { $0.id == job.id }
        jobs.append(job)
        write(jobs)
    }

    static func remove(id: String) {
        lock.lock(); defer { lock.unlock() }
        var jobs = (try? JSONDecoder().decode([SavedJob].self, from: (try? Data(contentsOf: fileURL)) ?? Data())) ?? []
        jobs.removeAll { $0.id == id }
        write(jobs)
    }
}
