import Foundation

// Plain-Swift checks for the download options and link rules. Run: scripts/run-tests.sh
var failures = 0
func check(_ ok: Bool, _ what: String) { if !ok { failures += 1; print("FAIL: \(what)") } }

let audio = YTDLPService.buildDownloadArgs(url: "https://youtu.be/x", format: .mp3, quality: .best,
                                           cookieBrowser: "", downloadDir: "/tmp/d", ffmpegDir: "/opt/homebrew/bin")
check(audio.contains("--embed-metadata"), "audio embeds metadata")
check(audio.contains("--embed-thumbnail"), "audio embeds cover art")
check(audio.contains("--no-playlist"), "single downloads never expand a playlist")
check(audio.contains("^Music$"), "YouTube category 'Music' is cleared when no genre is set")
check(!audio.contains(where: { $0.hasSuffix(":%(genre)s") }), "no genre rule when genre is empty")
check(audio.last == "https://youtu.be/x" && audio.dropLast().last == "--", "url comes last after --")

let tagged = YTDLPService.buildDownloadArgs(url: "https://youtu.be/x", format: .mp3, quality: .best,
                                            cookieBrowser: "", downloadDir: "/tmp/d", ffmpegDir: "",
                                            genre: "Funk:%(x)s", genreFolder: true)
check(tagged.contains("Funk(x)s:%(genre)s") || tagged.contains(where: { $0.hasSuffix(":%(genre)s") }), "genre rule present")
check(!tagged.contains("Funk:%(x)s:%(genre)s"), "genre text is sanitised")
check(tagged.contains(where: { $0.hasPrefix("Funk") && $0.hasSuffix("/%(title)s.%(ext)s") }), "genre folder in output template")
check(YTDLPService.sanitizeGenre("  Hip-Hop/R&B: ") == "Hip-Hop/R&B", "sanitizeGenre strips colons and trims")

let video = YTDLPService.buildDownloadArgs(url: "https://youtu.be/x", format: .mp4, quality: .q720,
                                           cookieBrowser: "chrome", downloadDir: "/tmp/d", ffmpegDir: "")
check(!video.contains("--embed-metadata"), "video downloads are not retagged")
check(video.contains("--cookies-from-browser") && video.contains("chrome"), "cookie browser passed")

check(YTDLPService.videoID(from: "https://youtu.be/3t4p8Rsm1pM?si=abc") == "3t4p8Rsm1pM", "youtu.be id")
check(YTDLPService.videoID(from: "https://www.youtube.com/watch?v=3t4p8Rsm1pM&list=PLx") == "3t4p8Rsm1pM", "watch id with list")
check(YTDLPService.videoID(from: "https://www.youtube.com/shorts/abc123") == "abc123", "shorts id")
check(YTDLPService.videoID(from: "https://example.com/watch?v=1") == nil, "other sites have no id")
check(!YTDLPService.isPlaylistOnlyLink("https://www.youtube.com/watch?v=abc&list=PLx"), "video+list is a single video")
check(YTDLPService.isPlaylistOnlyLink("https://www.youtube.com/playlist?list=PLx"), "playlist page is a playlist")
check(YTDLPService.buildInfoArgs(url: "u", cookieBrowser: "").contains("--no-playlist"), "info lookup is single-video")

if CommandLine.arguments.contains("--print-audio-args") {
    let a = YTDLPService.buildDownloadArgs(url: "https://youtu.be/3t4p8Rsm1pM", format: .mp3, quality: .best,
                                           cookieBrowser: "", downloadDir: CommandLine.arguments.last!, ffmpegDir: "/opt/homebrew/bin")
    print(String(data: try! JSONSerialization.data(withJSONObject: a), encoding: .utf8)!)
    exit(0)
}
if let i = CommandLine.arguments.firstIndex(of: "--identify") {
    let r = YTDLPService.identifyByAudio(path: CommandLine.arguments[i + 1])
    print("\(r.status) | \(r.artist) | \(r.title)")
    exit(0)
}
if let i = CommandLine.arguments.firstIndex(of: "--upgrade") {
    print(YTDLPService.upgradeToID3v24(path: CommandLine.arguments[i + 1], clearGenre: CommandLine.arguments.contains("--clear-genre")) ? "UPGRADED" : "NOT UPGRADED")
    exit(0)
}
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
