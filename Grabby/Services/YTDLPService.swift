import Foundation

enum BinarySource: String, Equatable {
    case managed
    case bundled
    case homebrew
    case missing

    var label: String {
        switch self {
        case .managed: return "Managed"
        case .bundled: return "Bundled"
        case .homebrew: return "Homebrew"
        case .missing: return "Missing"
        }
    }
}

struct BinaryStatus: Equatable {
    let name: String
    let path: String
    let source: BinarySource

    var isAvailable: Bool {
        source != .missing && !path.isEmpty
    }

    var pathLabel: String {
        isAvailable ? path : "Missing"
    }
}

struct DependencyStatus: Equatable {
    let ytdlp: BinaryStatus
    let ffmpeg: BinaryStatus
}

struct ParsedYTDLPLine: Equatable {
    var progress: Double?
    var speed: String?
    var eta: String?
    var destination: String?
    var size: String?
    var finalPath: String?

    var isEmpty: Bool {
        progress == nil &&
        speed == nil &&
        eta == nil &&
        destination == nil &&
        size == nil &&
        finalPath == nil
    }
}

actor YTDLPService {
    static let shared = YTDLPService()

    // Static regex for progress parsing (compiled once, reused across downloads)
    private static let finalPathPrefix = "__GRABBY_FINAL_PATH__:"
    private static let progressRegex = try! NSRegularExpression(pattern: #"(\d+\.?\d*)%"#)
    private static let speedRegex = try! NSRegularExpression(pattern: #"(\d+\.?\d*\s*[KMG]iB/s)"#)
    private static let etaRegex = try! NSRegularExpression(pattern: #"ETA\s+(\S+)"#)
    private static let destRegex = try! NSRegularExpression(pattern: #"Destination:\s+(.+)$"#, options: .anchorsMatchLines)
    private static let sizeRegex = try! NSRegularExpression(pattern: #"of\s+~?\s*(\d+\.?\d*\s*[KMG]iB)"#)

    // Static so nonisolated functions can access without data race
    private static let errorPatterns: [(String, String)] = [
        ("Sign in to confirm your age|age-restricted",
         "This video is age-restricted. Sign into YouTube in your browser and select that browser for cookies."),
        ("Private video|Video unavailable",
         "This video is private or unavailable."),
        ("geo.?restricted|not available in your country",
         "This video is geo-restricted and not available in your region."),
        ("copyright",
         "This video was removed due to a copyright claim."),
        ("Sign in|login required|cookies",
         "YouTube requires login. Select your browser in Settings and make sure you're signed into YouTube."),
        ("HTTP Error 429|Too Many Requests",
         "Rate limited by YouTube. Wait a few minutes and try again."),
        ("HTTP Error 403|Forbidden",
         "Access forbidden. Try selecting a different browser for cookies."),
        ("is not a valid URL|Unsupported URL",
         "This doesn't look like a valid YouTube URL."),
        ("No video formats found",
         "No downloadable formats found for this video."),
    ]

    nonisolated static func buildInfoArgs(url: String, cookieBrowser: String) -> [String] {
        var args = ["--dump-json", "--no-download", "--no-playlist"]
        if !cookieBrowser.isEmpty {
            args += ["--cookies-from-browser", cookieBrowser]
        }
        args += ["--", url]
        return args
    }

    nonisolated static func buildPlaylistArgs(url: String, cookieBrowser: String) -> [String] {
        var args = ["--flat-playlist", "--dump-json", "--no-download"]
        if !cookieBrowser.isEmpty {
            args += ["--cookies-from-browser", cookieBrowser]
        }
        args += ["--", url]
        return args
    }

    nonisolated static func buildDownloadArgs(
        url: String,
        format: DownloadFormat,
        quality: VideoQuality,
        cookieBrowser: String,
        downloadDir: String,
        ffmpegDir: String,
        genre: String = "",
        genreFolder: Bool = false
    ) -> [String] {
        let cleanGenre = sanitizeGenre(genre)
        let template = (genreFolder && !cleanGenre.isEmpty)
            ? "\(cleanGenre.replacingOccurrences(of: "/", with: "-"))/%(title)s.%(ext)s"
            : "%(title)s.%(ext)s"
        var args = [
            "--newline", "--progress",
            "--no-playlist",
            "--restrict-filenames",
            "--paths", downloadDir,
            "--print", "after_move:\(finalPathPrefix)%(filepath)s",
            "-o", template,
        ]

        if !ffmpegDir.isEmpty {
            args += ["--ffmpeg-location", ffmpegDir]
        }

        if !cookieBrowser.isEmpty {
            args += ["--cookies-from-browser", cookieBrowser]
        }

        if format.isAudio {
            args += ["-x", "--audio-format", format.rawValue, "--audio-quality", "0"]
            // Write tags: split "Artist - Title" titles into artist and title. If a title
            // doesn't match, yt-dlp only warns and keeps the full title.
            args += [
                "--embed-metadata",
                "--parse-metadata", "title:(?P<artist>.+?)\\s+[-\u{2013}\u{2014}]\\s+(?P<title>.+)",
                // Tidy the title: drop "(Official Video)" style brackets and "| Album" suffixes,
                // then collapse repeated spaces.
                "--replace-in-metadata", "title",
                "(?i)\\s*[\\(\\[][^\\)\\]]*(official|oficial|video|audio|visuali[sz]er|lyrics?)[^\\)\\]]*[\\)\\]]", "",
                "--replace-in-metadata", "title", "\\s+[|\u{FF5C}]\\s+.*$", "",
                "--replace-in-metadata", "title,artist", "\\s{2,}", " ",
                "--embed-thumbnail", "--convert-thumbnails", "jpg",
            ]
            // Genre: only what the user typed. YouTube's own category ("Music") is never written.
            if cleanGenre.isEmpty {
                args += ["--replace-in-metadata", "genre", "^Music$", ""]
            } else {
                // "%(id).0s" is empty text: it makes yt-dlp read the left side as literal text, not a field name.
                args += ["--parse-metadata", "\(cleanGenre)%(id).0s:%(genre)s"]
            }
        } else {
            let fmtArg: [String]
            switch quality {
            case .best:
                fmtArg = format == .mp4
                    ? ["-f", "bestvideo[ext=mp4]+bestaudio[ext=m4a]/best[ext=mp4]/best"]
                    : ["-f", "bestvideo+bestaudio/best"]
            case .q1080: fmtArg = ["-f", "bestvideo[height<=1080]+bestaudio/best[height<=1080]"]
            case .q720:  fmtArg = ["-f", "bestvideo[height<=720]+bestaudio/best[height<=720]"]
            case .q480:  fmtArg = ["-f", "bestvideo[height<=480]+bestaudio/best[height<=480]"]
            case .q360:  fmtArg = ["-f", "bestvideo[height<=360]+bestaudio/best[height<=360]"]
            }
            args += fmtArg
            args += ["--merge-output-format", format.rawValue]
        }

        args += ["--", url]
        return args
    }

    /// Keep genre text safe to use inside a yt-dlp field template and a folder name.
    nonisolated static func sanitizeGenre(_ raw: String) -> String {
        let banned = CharacterSet(charactersIn: ":%\\\n\r\t")
        return raw.unicodeScalars.filter { !banned.contains($0) }
            .map(String.init).joined().trimmingCharacters(in: .whitespaces)
    }

    /// The video id for a YouTube link, used to spot duplicates. Nil for other sites.
    nonisolated static func videoID(from urlString: String) -> String? {
        guard let comps = URLComponents(string: urlString), let host = comps.host?.lowercased() else { return nil }
        if host.hasSuffix("youtu.be") {
            let id = comps.path.split(separator: "/").first.map(String.init)
            return (id?.isEmpty ?? true) ? nil : id
        }
        guard host.hasSuffix("youtube.com") else { return nil }
        if let v = comps.queryItems?.first(where: { $0.name == "v" })?.value, !v.isEmpty { return v }
        let parts = comps.path.split(separator: "/").map(String.init)
        if parts.count >= 2, ["shorts", "embed", "live"].contains(parts[0]) { return parts[1] }
        return nil
    }

    /// True when a link points at a single video even if it also carries a list= parameter.
    nonisolated static func isPlaylistOnlyLink(_ urlString: String) -> Bool {
        let hasList = urlString.contains("list=") || urlString.contains("/playlist?")
        return hasList && videoID(from: urlString) == nil
    }

    nonisolated static func parseOutputLine(_ rawLine: String) -> ParsedYTDLPLine? {
        let s = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        if let finalPath = parseFinalPath(s) {
            return ParsedYTDLPLine(finalPath: finalPath)
        }

        let range = NSRange(s.startIndex..., in: s)
        var parsed = ParsedYTDLPLine()

        if let m = progressRegex.firstMatch(in: s, range: range),
           let r = Range(m.range(at: 1), in: s),
           let val = Double(s[r]) {
            parsed.progress = val
        }
        if let m = speedRegex.firstMatch(in: s, range: range),
           let r = Range(m.range(at: 1), in: s) {
            parsed.speed = String(s[r])
        }
        if let m = etaRegex.firstMatch(in: s, range: range),
           let r = Range(m.range(at: 1), in: s) {
            parsed.eta = String(s[r])
        }
        if let m = destRegex.firstMatch(in: s, range: range),
           let r = Range(m.range(at: 1), in: s) {
            parsed.destination = String(s[r]).trimmingCharacters(in: .whitespaces)
        }
        if let m = sizeRegex.firstMatch(in: s, range: range),
           let r = Range(m.range(at: 1), in: s) {
            parsed.size = String(s[r])
        }

        return parsed.isEmpty ? nil : parsed
    }

    nonisolated static func managedToolsDir() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Grabby/bin", isDirectory: true)
    }

    nonisolated static func managedYTDLPPath() -> String {
        managedToolsDir().appendingPathComponent("yt-dlp").path
    }

    nonisolated static func bundledBinaryPath(named name: String) -> String? {
        guard let path = Bundle.main.path(forResource: name, ofType: nil),
              FileManager.default.isExecutableFile(atPath: path) else {
            return nil
        }
        return path
    }

    nonisolated static func homebrewBinaryPath(named name: String) -> String? {
        for path in ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)"] {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    nonisolated static func resolveBinary(name: String, candidates: [(BinarySource, String?)]) -> BinaryStatus {
        for (source, path) in candidates {
            if let path, FileManager.default.isExecutableFile(atPath: path) {
                return BinaryStatus(name: name, path: path, source: source)
            }
        }
        return BinaryStatus(name: name, path: "", source: .missing)
    }

    nonisolated static func resolveYTDLP() -> BinaryStatus {
        resolveBinary(name: "yt-dlp", candidates: [
            (.managed, managedYTDLPPath()),
            // A maintained Homebrew copy beats the one shipped in the app, which goes stale
            // and then gets 403 errors from YouTube.
            (.homebrew, homebrewBinaryPath(named: "yt-dlp")),
            (.bundled, bundledBinaryPath(named: "yt-dlp")),
        ])
    }

    nonisolated static func resolveFFmpeg() -> BinaryStatus {
        resolveBinary(name: "ffmpeg", candidates: [
            (.bundled, bundledBinaryPath(named: "ffmpeg")),
            (.homebrew, homebrewBinaryPath(named: "ffmpeg")),
        ])
    }

    private func ytdlpPath() -> String {
        Self.resolveYTDLP().path
    }

    private func ffmpegDir() -> String {
        let ffmpeg = Self.resolveFFmpeg()
        guard ffmpeg.isAvailable else { return "" }
        return (ffmpeg.path as NSString).deletingLastPathComponent
    }

    private func enhancedEnv() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let extra = [ffmpegDir(), "/opt/homebrew/bin", "/usr/local/bin"].filter { !$0.isEmpty }
        let current = env["PATH"] ?? ""
        env["PATH"] = (extra + [current]).joined(separator: ":")
        return env
    }

    nonisolated static func parseErrorText(_ text: String) -> String {
        for (pattern, message) in errorPatterns {
            if let _ = text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) {
                return message
            }
        }
        let lines = text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.contains("WARNING") }
        if let last = lines.last {
            return last.hasPrefix("ERROR:") ? String(last.dropFirst(6)).trimmingCharacters(in: .whitespaces) : last
        }
        return "Download failed. Check the URL and try again."
    }

    func checkDeps() -> (ytdlp: Bool, ffmpeg: Bool) {
        let status = dependencyStatus()
        return (status.ytdlp.isAvailable, status.ffmpeg.isAvailable)
    }

    func dependencyStatus() -> DependencyStatus {
        DependencyStatus(
            ytdlp: Self.resolveYTDLP(),
            ffmpeg: Self.resolveFFmpeg()
        )
    }

    private func validateURL(_ url: String) throws {
        guard let parsed = URL(string: url),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            throw GrabbyError.ytdlp("Only http/https URLs are supported.")
        }
    }

    nonisolated static func parseFinalPath(_ line: String) -> String? {
        guard line.hasPrefix(finalPathPrefix) else { return nil }
        let path = String(line.dropFirst(finalPathPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }

    func fetchInfo(url: String, cookieBrowser: String) async throws -> VideoInfo {
        try validateURL(url)
        let (stdout, stderr, code) = try await run(
            args: Self.buildInfoArgs(url: url, cookieBrowser: cookieBrowser),
            timeout: 60
        )
        guard code == 0 else {
            throw GrabbyError.ytdlp(Self.parseErrorText(stderr))
        }
        guard let data = stdout.data(using: .utf8) else {
            throw GrabbyError.ytdlp("Failed to parse video info")
        }
        return try JSONDecoder().decode(VideoInfo.self, from: data)
    }

    func fetchPlaylist(url: String, cookieBrowser: String) async throws -> [PlaylistEntry] {
        try validateURL(url)
        let (stdout, stderr, code) = try await run(
            args: Self.buildPlaylistArgs(url: url, cookieBrowser: cookieBrowser),
            timeout: 120
        )
        guard code == 0 else {
            throw GrabbyError.ytdlp(Self.parseErrorText(stderr))
        }
        let maxEntries = 500
        var entries: [PlaylistEntry] = []
        for (i, line) in stdout.split(separator: "\n").enumerated() {
            guard !line.isEmpty else { continue }
            guard entries.count < maxEntries else { break }
            if let data = line.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let id = json["id"] as? String ?? "\(i)"
                let title = json["title"] as? String ?? "Track \(i + 1)"
                let entryURL = json["url"] as? String ?? json["webpage_url"] as? String ?? id
                let duration = json["duration"] as? Int ?? 0
                entries.append(PlaylistEntry(id: id, title: title, url: entryURL, duration: duration))
            }
        }
        return entries
    }

    func startDownload(
        job: DownloadJob,
        format: DownloadFormat,
        quality: VideoQuality,
        cookieBrowser: String,
        downloadDir: String
    ) async {
        let dir = downloadDir.isEmpty
            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/Grabby").path
            : downloadDir

        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        let execPath = ytdlpPath()
        let env = enhancedEnv()
        let tagOptions = Self.loadTagOptions()
        let args = Self.buildDownloadArgs(
            url: job.url,
            format: format,
            quality: quality,
            cookieBrowser: cookieBrowser,
            downloadDir: dir,
            ffmpegDir: ffmpegDir(),
            genre: tagOptions.genre,
            genreFolder: tagOptions.genreFolder
        )

        guard !ffmpegDir().isEmpty else {
            await MainActor.run {
                job.status = .error
                job.error = "ffmpeg is missing, so audio and merged video can't be made. Install it with: brew install ffmpeg"
            }
            return
        }

        guard !execPath.isEmpty else {
            await MainActor.run {
                job.status = .error
                job.error = "yt-dlp is missing. Rebuild Grabby or install yt-dlp first."
            }
            return
        }

        // Create process on MainActor before dispatching to background (avoids race on job.process)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: execPath)
        process.arguments = args
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.qualityOfService = .userInitiated

        await MainActor.run {
            job.process = process
            job.status = .downloading
        }

        // Run blocking I/O off the cooperative thread pool
        let capturedDir = dir
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {

                do {
                    try process.run()
                } catch {
                    DispatchQueue.main.async {
                        job.status = .error
                        job.error = error.localizedDescription
                    }
                    continuation.resume()
                    return
                }

                let handle = pipe.fileHandleForReading
                var lastLines: [String] = []  // Only keep last 50 lines for error parsing
                var resolvedFinalPath = ""
                var lineBuffer = ""

                func processLine(_ rawLine: String) {
                    let s = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !s.isEmpty else { return }

                    lastLines.append(s)
                    if lastLines.count > 50 { lastLines = Array(lastLines.suffix(50)) }

                    guard let parsed = Self.parseOutputLine(s) else { return }

                    if let finalPath = parsed.finalPath {
                        resolvedFinalPath = finalPath
                        DispatchQueue.main.async { job.filename = finalPath }
                        return
                    }

                    if let progress = parsed.progress {
                        DispatchQueue.main.async { job.progress = progress }
                    }
                    if let speed = parsed.speed {
                        DispatchQueue.main.async { job.speed = speed }
                    }
                    if let eta = parsed.eta {
                        DispatchQueue.main.async { job.eta = eta }
                    }
                    if let destination = parsed.destination {
                        DispatchQueue.main.async { job.filename = destination }
                    }
                    if let size = parsed.size {
                        DispatchQueue.main.async { job.filesizeStr = size }
                    }
                }

                while true {
                    let data = handle.availableData
                    if data.isEmpty { break }
                    guard let text = String(data: data, encoding: .utf8) else { continue }

                    lineBuffer += text

                    while let newlineRange = lineBuffer.range(of: "\n") {
                        let line = String(lineBuffer[..<newlineRange.lowerBound])
                        lineBuffer.removeSubrange(lineBuffer.startIndex...newlineRange.lowerBound)
                        processLine(line)
                    }
                }

                if !lineBuffer.isEmpty {
                    processLine(lineBuffer)
                }

                handle.closeFile()  // Explicitly close read-side fd
                process.waitUntilExit()
                let exitCode = process.terminationStatus

                DispatchQueue.main.async {
                    if exitCode == 0 {
                        job.status = .done
                        job.progress = 100
                        if !resolvedFinalPath.isEmpty {
                            job.filename = resolvedFinalPath
                        } else if job.filename.isEmpty || !FileManager.default.fileExists(atPath: job.filename) {
                            if let files = try? FileManager.default.contentsOfDirectory(atPath: capturedDir) {
                                let sorted = files.compactMap { name -> (String, Date)? in
                                    let path = "\(capturedDir)/\(name)"
                                    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                                          let date = attrs[.modificationDate] as? Date else { return nil }
                                    return (path, date)
                                }.sorted { $0.1 > $1.1 }
                                job.filename = sorted.first?.0 ?? ""
                            }
                        }
                    } else if job.status != .cancelled {
                        job.status = .error
                        job.error = YTDLPService.parseErrorText(lastLines.joined(separator: "\n"))
                    }
                    job.process = nil  // Release Process + pipe references
                }

                continuation.resume()
            }
        }
    }

    func updateYTDLP() async -> String {
        let current = Self.resolveYTDLP()
        guard current.isAvailable else {
            return "yt-dlp is missing. Rebuild Grabby or install yt-dlp first."
        }

        if current.source == .homebrew {
            return "Grabby is using Homebrew yt-dlp. Update it with Homebrew instead of modifying it from inside the app."
        }

        let execPath: String
        let installedManagedCopy: Bool

        do {
            if current.source == .managed {
                execPath = current.path
                installedManagedCopy = false
            } else {
                execPath = try installManagedYTDLPIfNeeded()
                installedManagedCopy = true
            }

            let (stdout, stderr, code) = try await run(execPath: execPath, args: ["-U"], timeout: 60)
            let output = stdout + stderr
            if output.lowercased().contains("is up to date") {
                return installedManagedCopy
                    ? "Managed yt-dlp installed and is already up to date."
                    : "Managed yt-dlp is already up to date."
            } else if code == 0 {
                return installedManagedCopy
                    ? "Managed yt-dlp installed and updated successfully."
                    : "Managed yt-dlp updated successfully."
            } else {
                return "Update failed: \(output.prefix(200))"
            }
        } catch {
            return "Update failed: \(error.localizedDescription)"
        }
    }

    // Run yt-dlp and capture all output -- runs blocking I/O off cooperative pool
    private func run(execPath explicitExecPath: String? = nil, args: [String], timeout: TimeInterval) async throws -> (String, String, Int32) {
        let execPath = explicitExecPath ?? ytdlpPath()
        let env = enhancedEnv()

        guard !execPath.isEmpty else {
            throw GrabbyError.general("yt-dlp is missing. Rebuild Grabby or install yt-dlp first.")
        }

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: execPath)
                process.arguments = args
                process.environment = env

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                // Timeout
                let timer = DispatchWorkItem { process.terminate() }

                do {
                    try process.run()
                } catch {
                    timer.cancel()
                    continuation.resume(throwing: error)
                    return
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)

                // Read BEFORE waitUntilExit to avoid pipe buffer deadlock
                let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                stdoutPipe.fileHandleForReading.closeFile()
                stderrPipe.fileHandleForReading.closeFile()
                process.waitUntilExit()
                timer.cancel()

                continuation.resume(returning: (
                    String(data: stdoutData, encoding: .utf8) ?? "",
                    String(data: stderrData, encoding: .utf8) ?? "",
                    process.terminationStatus
                ))
            }
        }
    }

    private func installManagedYTDLPIfNeeded() throws -> String {
        let managedPath = Self.managedYTDLPPath()
        if FileManager.default.isExecutableFile(atPath: managedPath) {
            return managedPath
        }

        guard let bundledPath = Self.bundledBinaryPath(named: "yt-dlp") else {
            throw GrabbyError.general("Managed updates require the bundled yt-dlp binary. Rebuild Grabby if it is missing.")
        }

        let managedDir = Self.managedToolsDir()
        try FileManager.default.createDirectory(at: managedDir, withIntermediateDirectories: true)

        if FileManager.default.fileExists(atPath: managedPath) {
            try FileManager.default.removeItem(atPath: managedPath)
        }

        try FileManager.default.copyItem(atPath: bundledPath, toPath: managedPath)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: managedPath)
        return managedPath
    }
}

enum GrabbyError: LocalizedError {
    case ytdlp(String)
    case general(String)

    var errorDescription: String? {
        switch self {
        case .ytdlp(let msg): return msg
        case .general(let msg): return msg
        }
    }
}

// MARK: - Tag options, ID3 upgrade and optional audio identification

struct TagOptions {
    var genre = ""
    var genreFolder = false
    var identifyAudio = false
}

struct IdentifyResult {
    let status: String      // CONFIRMED, REVIEW, NOT IDENTIFIED, LOOKUP ERROR, UNAVAILABLE
    let artist: String
    let title: String
}

extension YTDLPService {
    nonisolated static func prefsFileURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Grabby/prefs.json")
    }

    nonisolated static func loadTagOptions() -> TagOptions {
        guard let data = try? Data(contentsOf: prefsFileURL()),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return TagOptions() }
        return TagOptions(
            genre: json["genre"] as? String ?? "",
            genreFolder: json["genre_folder"] as? Bool ?? false,
            identifyAudio: json["identify_audio"] as? Bool ?? false
        )
    }

    /// ffmpeg writes ID3v2.3 when it embeds a cover. Rewrite the tags as v2.4 without touching the audio.
    nonisolated static func upgradeToID3v24(path: String, clearGenre: Bool = false) -> Bool {
        let ffmpeg = resolveFFmpeg()
        guard ffmpeg.isAvailable, path.lowercased().hasSuffix(".mp3") else { return false }
        let tmp = path + ".v24.mp3"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg.path)
        p.arguments = ["-y", "-loglevel", "error", "-i", path, "-map", "0", "-c", "copy",
                       "-map_metadata", "0", "-id3v2_version", "4", "-write_id3v1", "0"]
            + (clearGenre ? ["-metadata", "genre="] : []) + [tmp]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        guard p.terminationStatus == 0,
              let size = (try? FileManager.default.attributesOfItem(atPath: tmp))?[.size] as? Int64, size > 0 else {
            try? FileManager.default.removeItem(atPath: tmp)
            return false
        }
        do {
            _ = try FileManager.default.replaceItemAt(URL(fileURLWithPath: path), withItemAt: URL(fileURLWithPath: tmp))
            return true
        } catch {
            try? FileManager.default.removeItem(atPath: tmp)
            return false
        }
    }

    nonisolated static func identifyScriptURL() -> URL {
        managedToolsDir().appendingPathComponent("grabby_identify.py")
    }

    /// Optional: look the song up by its audio and fill artist/title only when the lookup and the
    /// existing title agree. Anything doubtful goes to review.csv. Needs `uv` (brew install uv).
    nonisolated static func identifyByAudio(path: String) -> IdentifyResult {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let uvCandidates = ["\(home)/.local/bin/uv", "/opt/homebrew/bin/uv", "/usr/local/bin/uv"]
        guard let uv = uvCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return IdentifyResult(status: "UNAVAILABLE", artist: "", title: "")
        }
        do {
            try FileManager.default.createDirectory(at: managedToolsDir(), withIntermediateDirectories: true)
            try identifyScript.write(to: identifyScriptURL(), atomically: true, encoding: .utf8)
        } catch {
            return IdentifyResult(status: "UNAVAILABLE", artist: "", title: "")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: uv)
        p.arguments = ["run", "--no-project", "--python", "3.12", "--with", "mutagen", "--with", "shazamio",
                       "python3", identifyScriptURL().path, path,
                       managedToolsDir().deletingLastPathComponent().appendingPathComponent("review.csv").path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return IdentifyResult(status: "UNAVAILABLE", artist: "", title: "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let last = String(data: data, encoding: .utf8)?
            .split(separator: "\n").last.map(String.init) ?? ""
        guard let d = last.data(using: .utf8),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: String] else {
            return IdentifyResult(status: "LOOKUP ERROR", artist: "", title: "")
        }
        return IdentifyResult(status: j["status"] ?? "LOOKUP ERROR", artist: j["artist"] ?? "", title: j["title"] ?? "")
    }

    private static let identifyScript = #"""
import sys, os, re, csv, json, asyncio, unicodedata, hashlib
from mutagen.id3 import ID3, TPE1, TIT2, ID3NoHeaderError

path, review = sys.argv[1], sys.argv[2]

def words(x):
    x = unicodedata.normalize('NFKD', x or '')
    x = ''.join(c for c in x if not unicodedata.combining(c)).lower()
    x = re.sub(r'[\(\[].*?[\)\]]', ' ', x)
    return set(re.findall(r'\w+', x)) - {'the', 'a', 'feat', 'ft', 'official', 'video', 'audio'}

def covered(a, b):
    return bool(words(a)) and len(words(a) & words(b)) / len(words(a)) >= 0.75

def audio_hash(p):
    x = open(p, 'rb').read()
    if x[:3] == b'ID3':
        x = x[10 + ((x[6] << 21) | (x[7] << 14) | (x[8] << 7) | x[9]):]
    return hashlib.sha256(x.lstrip(b'\0')).hexdigest()

def out(status, artist='', title=''):
    print(json.dumps({'status': status, 'artist': artist, 'title': title}))

try:
    tags = ID3(path)
except ID3NoHeaderError:
    tags = ID3()
cur_artist = str(tags['TPE1'].text[0]) if 'TPE1' in tags else ''
cur_title = str(tags['TIT2'].text[0]) if 'TIT2' in tags else os.path.splitext(os.path.basename(path))[0]
name = f'{cur_artist} {cur_title}'.strip()

async def lookup():
    # The service stalls for a few minutes at a time; the same file works once it recovers.
    from shazamio import Shazam
    last = None
    for pause in (0, 30, 150):
        if pause: await asyncio.sleep(pause)
        try:
            return (await asyncio.wait_for(Shazam().recognize(path), 40)).get('track')
        except Exception as e:
            last = e
    raise last

try:
    tr = asyncio.run(lookup())
except Exception:
    out('LOOKUP ERROR'); sys.exit(0)

def log(status, a, t):
    new = not os.path.exists(review)
    with open(review, 'a', newline='') as f:
        w = csv.writer(f)
        if new: w.writerow(['file', 'status', 'current_artist', 'current_title', 'audio_artist', 'audio_title'])
        w.writerow([path, status, cur_artist, cur_title, a, t])

if not tr:
    log('NOT IDENTIFIED', '', ''); out('NOT IDENTIFIED'); sys.exit(0)
aa, at = tr.get('subtitle', ''), tr.get('title', '')
if covered(at, name) and bool(words(aa) & words(name)):
    before = audio_hash(path)
    tags.setall('TPE1', [TPE1(encoding=3, text=aa)])
    tags.setall('TIT2', [TIT2(encoding=3, text=at)])
    tags.save(path, v2_version=4)
    if audio_hash(path) != before:
        log('INTEGRITY FAILED', aa, at); out('LOOKUP ERROR'); sys.exit(0)
    out('CONFIRMED', aa, at)
else:
    log('REVIEW', aa, at); out('REVIEW', aa, at)
"""#
}
