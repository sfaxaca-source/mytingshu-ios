import Foundation
import AVFoundation
import MediaPlayer
import UIKit

/// 格式化播放秒数（如 10:01 或 1:05:20）
func formatPlaybackTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds > 0 else { return "00:00" }
    let total = Int(seconds)
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    if h > 0 {
        return String(format: "%d:%02d:%02d", h, m, s)
    }
    return String(format: "%02d:%02d", m, s)
}

// MARK: - 播放引擎（后台播放 + 锁屏控制 + 倍速 + 定时关闭）

@MainActor
final class PlayerEngine: ObservableObject {
    static let shared = PlayerEngine()

    @Published private(set) var book: Book?
    @Published private(set) var episodes: [Episode] = []
    @Published private(set) var index: Int = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var isLoading = false
    @Published var position: Double = 0
    @Published var duration: Double = 0
    @Published var rate: Float {
        didSet { UserDefaults.standard.set(rate, forKey: "rate_v1") }
    }
    @Published var errorText: String?
    @Published var sleepDeadline: Date?
    @Published private(set) var isResuming = false
    @Published var resumeError: String?

    /// 跳过片头 / 片尾（秒），0 = 不跳过
    @Published var skipIntro: Double {
        didSet { UserDefaults.standard.set(skipIntro, forKey: "skip_intro_v1") }
    }
    @Published var skipOutro: Double {
        didSet { UserDefaults.standard.set(skipOutro, forKey: "skip_outro_v1") }
    }

    /// 听完当前这一集就停（不自动续下一集）
    @Published var stopAfterEpisode: Bool {
        didSet { UserDefaults.standard.set(stopAfterEpisode, forKey: "stop_after_episode_v1") }
    }

    /// 本集是否已经跳过片头（避免反复 seek）
    private var appliedIntro = false
    /// 断点续播待跳转的精确秒数（等 AVPlayerItem readyToPlay 后精确 seek，避免流媒体起播丢 seek）
    private var pendingSeekPosition: Double?
    /// 加载代际号，防止快速切集/续播时旧请求覆盖新状态
    private var loadGeneration = 0

    private init() {
        rate = UserDefaults.standard.object(forKey: "rate_v1") as? Float ?? 1.0
        skipIntro = UserDefaults.standard.double(forKey: "skip_intro_v1")
        skipOutro = UserDefaults.standard.double(forKey: "skip_outro_v1")
        stopAfterEpisode = UserDefaults.standard.bool(forKey: "stop_after_episode_v1")
        observeAppLifecycle()
    }

    private var player: AVPlayer?
    private var timeObserver: Any?
    private var sleepTimer: Timer?
    private var sourceForCurrent: (any BookSource)?

    var currentEpisode: Episode? {
        guard index >= 0 && index < episodes.count else { return nil }
        return episodes[index]
    }

    /// 启动时调用：把音频会话设成后台可播放
    func prepareForBackgroundAudio() {
        configureAudioSession()
    }

    // MARK: 播放

    /// 片头片尾按「专辑」记（原版行为）；没设过就用全局默认值
    private var perBookSkip: [String: [Double]] {
        get { UserDefaults.standard.object(forKey: "skip_per_book_v1") as? [String: [Double]] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "skip_per_book_v1") }
    }

    /// 换书时把这本书自己的片头片尾读进来
    func loadSkipForCurrentBook() {
        guard let book else { return }
        if let v = perBookSkip[book.bookURL], v.count >= 2 {
            skipIntro = v[0]
            skipOutro = v[1]
        }
    }

    /// 把当前书调好的片头片尾存下来（只对这本专辑有效）
    func saveSkipForCurrentBook() {
        guard let book else { return }
        var d = perBookSkip
        d[book.bookURL] = [skipIntro, skipOutro]
        perBookSkip = d
    }

    func play(book: Book, episodes: [Episode], startAt: Int = 0, startPosition: Double = 0, autoPlay: Bool = true) {
        guard !episodes.isEmpty else { return }
        // 切书/切集前先把当前正在听的进度强制落盘
        persistCurrentProgress(force: true)

        let safeIndex = min(max(0, startAt), episodes.count - 1)
        let safePos = (startPosition.isFinite && startPosition > 1) ? startPosition : 0
        self.book = book
        self.episodes = episodes
        self.index = safeIndex
        self.sourceForCurrent = SourceRegistry.source(withId: book.sourceId)
        self.pendingSeekPosition = safePos > 1 ? safePos : nil
        self.position = safePos
        self.duration = 0
        self.appliedIntro = safePos > 1
        self.resumeError = nil
        loadSkipForCurrentBook()

        let ep = episodes[safeIndex]
        LibraryStore.shared.markPlayed(
            book: book,
            episode: safeIndex,
            title: ep.title,
            episodeURL: ep.url,
            position: safePos,
            duration: 0
        )
        Task { await load(autoPlay: autoPlay, initialPosition: safePos) }
    }

    /// 一键继续播放指定历史记录（精确恢复：哪部书 + 哪一集 + 哪一秒）
    func resume(_ entry: LibraryStore.HistoryEntry, autoPlay: Bool = true) async {
        guard !isResuming else { return }
        resumeError = nil

        // 如果当前播放器里正好就是这一本书的这一集且未失效，直接恢复播放/对齐秒数
        if let curBook = book,
           curBook.bookURL == entry.book.bookURL,
           index == entry.episodeIndex,
           let curItem = player?.currentItem,
           curItem.status != .failed {
            if entry.position > 1, position < 1 {
                seek(to: entry.position)
            }
            if autoPlay {
                player?.play()
                player?.rate = rate
                isPlaying = true
                updateNowPlaying()
            }
            return
        }

        guard let src = SourceRegistry.source(withId: entry.book.sourceId) else {
            resumeError = "找不到该书对应的书源，请先到「源管理与设置」确认书源已启用"
            return
        }

        isResuming = true
        defer { isResuming = false }

        do {
            var episodes: [Episode] = []
            var nextPage: Int? = 1
            var pageCount = 0
            while let p = nextPage {
                pageCount += 1
                let epPage = try await withTimeout(seconds: 30) {
                    try await offMain { try await src.episodePage(for: entry.book, page: p, pages: 2) }
                }
                let known = Set(episodes.map(\.url))
                episodes.append(contentsOf: epPage.episodes.filter { !known.contains($0.url) })
                nextPage = epPage.nextPage
                // 只要已经拉到目标集（或按 URL 命中）就立刻起播，不必把大长篇所有页都阻塞拉完
                let matchedByURL = !entry.episodeURL.isEmpty && episodes.contains(where: { $0.url == entry.episodeURL })
                if matchedByURL || episodes.count > entry.episodeIndex || pageCount >= 25 {
                    break
                }
            }

            guard !episodes.isEmpty else {
                resumeError = "续播失败：未能加载到章节列表"
                return
            }

            let targetIndex: Int
            if !entry.episodeURL.isEmpty, let byURL = episodes.firstIndex(where: { $0.url == entry.episodeURL }) {
                targetIndex = byURL
            } else {
                targetIndex = min(max(0, entry.episodeIndex), episodes.count - 1)
            }

            play(
                book: entry.book,
                episodes: episodes,
                startAt: targetIndex,
                startPosition: entry.position,
                autoPlay: autoPlay
            )

            // 若还有后续分页，后台补齐队列以便连续播放下一集
            if let remainStart = nextPage {
                let targetBookURL = entry.book.bookURL
                Task {
                    var p: Int? = remainStart
                    while let cur = p {
                        guard self.book?.bookURL == targetBookURL else { return }
                        guard let more = try? await offMain({ try await src.episodePage(for: entry.book, page: cur, pages: 2) }) else { return }
                        self.appendEpisodes(more.episodes)
                        p = more.nextPage
                    }
                }
            }
        } catch {
            resumeError = "续播失败：\((error as? LocalizedError)?.errorDescription ?? "\(error)")"
        }
    }

    /// 继续播放最近收听的那本书
    func resumeLastPlayed(autoPlay: Bool = true) async {
        guard let last = LibraryStore.shared.lastPlayed else { return }
        await resume(last, autoPlay: autoPlay)
    }

    /// 主动把当前正在播放的书/集/秒写入持久化存储
    func persistCurrentProgress(force: Bool = false) {
        guard let book, let ep = currentEpisode else { return }
        // 若正在等待断点 seek 就位，保留 pendingSeekPosition 而不是用 0 覆盖
        let effectivePos = pendingSeekPosition ?? position
        guard effectivePos.isFinite, effectivePos >= 0 else { return }
        LibraryStore.shared.updateProgress(
            bookURL: book.bookURL,
            episodeIndex: index,
            episodeTitle: ep.title,
            episodeURL: ep.url,
            position: effectivePos,
            duration: duration,
            forceSave: force
        )
    }

    /// 追加「懒加载」进来的章节：详情页首屏只加载一页，剩下的由后台拉齐后塞进播放队列。
    /// 只对同一本书生效、按 url 去重；**不动 `index`**，所以不影响正在播的那一集。
    func appendEpisodes(_ more: [Episode]) {
        guard book != nil, !more.isEmpty else { return }
        var list = episodes
        for e in more where !list.contains(where: { $0.url == e.url }) {
            list.append(e)
        }
        if list.count != episodes.count { episodes = list }
    }

    private func load(autoPlay: Bool, initialPosition: Double = 0) async {
        guard let book, let ep = currentEpisode, let src = sourceForCurrent else { return }
        loadGeneration += 1
        let gen = loadGeneration
        isLoading = true
        errorText = nil
        do {
            // 已经缓存过（旧版本留下的）就直接放本地文件
            let localURL = CacheManager.shared.localURL(for: ep.url)
            let item: AVPlayerItem
            if let localURL {
                item = AVPlayerItem(url: localURL)
            } else {
                // 解析音频地址必须带超时（源站那一跳卡住时，没超时就会永远 await，
                // 界面表现为"点进去没声音"且不报错）；也必须 offMain，否则页面解析会冻住主线程。
                let remote = try await withTimeout(seconds: 30) {
                    try await offMain { try await src.audioURL(for: ep) }
                }
                guard gen == loadGeneration else { return }
                let headers = src.audioHeaders(for: ep)
                if headers.isEmpty {
                    item = AVPlayerItem(url: remote)
                } else if src.streamsWithHeaders {
                    // 115 等支持 Range 的云盘直链：通过 AVURLAsset 注入同源请求头，保留原生流式播放与进度条拖动能力
                    var options: [String: Any] = [
                        "AVURLAssetHTTPHeaderFieldsKey": headers
                    ]
                    if let ua = headers.first(where: { $0.key.caseInsensitiveCompare("User-Agent") == .orderedSame })?.value,
                       !ua.isEmpty {
                        options["AVURLAssetHTTPUserAgentKey"] = ua
                    }
                    if let cookieStr = headers.first(where: { $0.key.caseInsensitiveCompare("Cookie") == .orderedSame })?.value {
                        let cookies = Self.httpCookies(from: cookieStr, for: remote)
                        if !cookies.isEmpty {
                            options[AVURLAssetHTTPCookiesKey] = cookies
                        }
                    }
                    let asset = AVURLAsset(url: remote, options: options)
                    item = AVPlayerItem(asset: asset)
                } else {
                    // 带请求头的 CDN（如部分网页源防盗链）走中转临时文件，避免影响原有书源播放。
                    let tempURL = try await withTimeout(seconds: 180) {
                        try await PlaybackTemp.fetch(remote, headers: headers)
                    }
                    guard gen == loadGeneration else { return }
                    item = AVPlayerItem(url: tempURL)
                }
            }
            guard gen == loadGeneration else { return }
            configureAudioSession()
            pendingSeekPosition = initialPosition > 1 ? initialPosition : nil
            duration = 0
            position = initialPosition > 1 ? initialPosition : 0
            appliedIntro = initialPosition > 1
            observeItemState(item, generation: gen)
            if player == nil {
                player = AVPlayer(playerItem: item)
                player?.automaticallyWaitsToMinimizeStalling = true
                addObservers()
            } else {
                player?.replaceCurrentItem(with: item)
            }
            if autoPlay {
                isPlaying = true
                if pendingSeekPosition == nil {
                    player?.play()
                    player?.rate = rate
                } else {
                    // 等待 readyToPlay 精确 seek 到断点后再出声，避免先冒出 00:00 的声音
                    player?.pause()
                }
            } else {
                player?.pause()
                isPlaying = false
            }
            updateNowPlaying()
            // 注：播放时自动预取（autoCacheNext）已按用户要求移除 —— App 不再自动下载任何音频。
        } catch {
            guard gen == loadGeneration else { return }
            errorText = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            isPlaying = false
        }
        if gen == loadGeneration {
            isLoading = false
        }
    }

    func toggle() {
        guard let player else { return }
        if player.rate > 0 {
            player.pause()
            isPlaying = false
            persistCurrentProgress(force: true)
        } else {
            if player.currentItem == nil {
                Task { await load(autoPlay: true, initialPosition: position) }
            } else {
                player.play()
                player.rate = rate
                isPlaying = true
            }
        }
        updateNowPlaying()
    }

    func next() {
        guard index + 1 < episodes.count else { return }
        index += 1
        pendingSeekPosition = nil
        if let book, let ep = currentEpisode {
            LibraryStore.shared.markPlayed(book: book, episode: index, title: ep.title, episodeURL: ep.url, position: 0, duration: 0)
        }
        Task { await load(autoPlay: true, initialPosition: 0) }
    }

    func previous() {
        guard index > 0 else { return }
        index -= 1
        pendingSeekPosition = nil
        if let book, let ep = currentEpisode {
            LibraryStore.shared.markPlayed(book: book, episode: index, title: ep.title, episodeURL: ep.url, position: 0, duration: 0)
        }
        Task { await load(autoPlay: true, initialPosition: 0) }
    }

    func seek(to seconds: Double) {
        let clamped = max(0, seconds)
        pendingSeekPosition = nil
        player?.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        position = clamped
        persistCurrentProgress(force: true)
    }

    /// 快进/快退（秒），负数=后退
    func skip(_ seconds: Double) {
        let upper = duration > 1 ? duration - 1 : position + abs(seconds)
        let target = max(0, min(position + seconds, upper))
        seek(to: target)
    }

    func setRate(_ r: Float) {
        rate = r
        if isPlaying { player?.rate = r }
    }

    /// 跳过片头 / 片尾
    private func applySkipRules(at seconds: Double) {
        // 片头：每集只跳一次
        if !appliedIntro {
            if skipIntro > 1 && seconds < skipIntro {
                appliedIntro = true
                seek(to: skipIntro)
                return
            }
            if seconds >= skipIntro || skipIntro <= 1 { appliedIntro = true }
        }
        // 片尾：剩得比设定值还少就进下一集
        if skipOutro > 1, duration > skipOutro + 10, duration - seconds <= skipOutro, index + 1 < episodes.count {
            next()
        }
    }

    func setSleep(minutes: Int?) {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepDeadline = nil
        guard let minutes else { return }
        sleepDeadline = Date().addingTimeInterval(TimeInterval(minutes * 60))
        sleepTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(minutes * 60), repeats: false) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.player?.pause()
                self.isPlaying = false
                self.sleepDeadline = nil
                self.persistCurrentProgress(force: true)
                self.updateNowPlaying()
            }
        }
    }

    // MARK: 内部

    private func configureAudioSession() {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .spokenAudio, options: [])
        try? s.setActive(true)
    }

    /// AVPlayerItem 的失败通知句柄（换集时先撤掉旧的）
    private var itemObservers: [NSObjectProtocol] = []
    private var itemStatusObservation: NSKeyValueObservation?

    private static func httpCookies(from cookieHeader: String, for url: URL) -> [HTTPCookie] {
        guard let host = url.host, !host.isEmpty else { return [] }
        let domain = host.hasSuffix(".115.com") ? ".115.com" : host
        var out: [HTTPCookie] = []
        for part in cookieHeader.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let name = String(trimmed[..<eq]).trimmingCharacters(in: .whitespacesAndNewlines)
            let value = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !value.isEmpty else { continue }
            let props: [HTTPCookiePropertyKey: Any] = [
                .domain: domain,
                .path: "/",
                .name: name,
                .value: value,
                .secure: url.scheme?.lowercased() == "https"
            ]
            if let c = HTTPCookie(properties: props) {
                out.append(c)
            }
        }
        return out
    }

    /// 监听 App 退到后台/即将退出，确保当前精确秒数立刻写盘不丢失
    private func observeAppLifecycle() {
        let names: [Notification.Name] = [
            UIApplication.willResignActiveNotification,
            UIApplication.didEnterBackgroundNotification,
            UIApplication.willTerminateNotification
        ]
        for name in names {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                Task { @MainActor in
                    self.persistCurrentProgress(force: true)
                }
            }
        }
    }

    /// 监听 AVPlayerItem 就绪（用于流媒体断点精确 seek）与失败通知
    private func observeItemState(_ item: AVPlayerItem, generation gen: Int) {
        for token in itemObservers { NotificationCenter.default.removeObserver(token) }
        itemObservers = []
        itemStatusObservation?.invalidate()
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
            guard let self else { return }
            switch observed.status {
            case .readyToPlay:
                let itemDur = observed.duration.seconds
                Task { @MainActor in
                    guard gen == self.loadGeneration else { return }
                    if itemDur.isFinite, itemDur > 0 { self.duration = itemDur }
                    guard let target = self.pendingSeekPosition else { return }
                    let safeTarget: Double
                    if itemDur.isFinite, itemDur > 3 {
                        safeTarget = min(target, itemDur - 2)
                    } else {
                        safeTarget = target
                    }
                    let cm = CMTime(seconds: max(0, safeTarget), preferredTimescale: 600)
                    self.player?.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                        guard let self else { return }
                        Task { @MainActor in
                            guard gen == self.loadGeneration else { return }
                            self.pendingSeekPosition = nil
                            self.position = max(0, safeTarget)
                            if self.isPlaying {
                                self.player?.play()
                                self.player?.rate = self.rate
                            }
                            self.updateNowPlaying()
                        }
                    }
                }
            case .failed:
                let why = observed.error?.localizedDescription ?? "加载失败"
                Task { @MainActor in
                    guard gen == self.loadGeneration else { return }
                    self.pendingSeekPosition = nil
                    self.errorText = "播放失败：\(why)"
                    self.isPlaying = false
                }
            default:
                break
            }
        }
        let names: [Notification.Name] = [.AVPlayerItemFailedToPlayToEndTime, .AVPlayerItemNewErrorLogEntry]
        for name in names {
            let token = NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) { [weak self] note in
                guard let self else { return }
                let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                let why = err?.localizedDescription ?? item.error?.localizedDescription ?? "未知原因"
                Task { @MainActor in
                    self.errorText = "播放失败：\(why)"
                    self.isPlaying = false
                }
            }
            itemObservers.append(token)
        }
    }

    private func addObservers() {
        guard let player else { return }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 600), queue: .main) { [weak self] t in
            guard let self else { return }
            let seconds = t.seconds
            Task { @MainActor in
                if let d = self.player?.currentItem?.duration.seconds, d.isFinite, d > 0 { self.duration = d }
                // 断点 seek 尚未落地前，不要用 0 秒覆盖已恢复的秒数
                if self.pendingSeekPosition != nil { return }
                guard seconds.isFinite, seconds >= 0 else { return }
                self.position = seconds
                self.persistCurrentProgress(force: false)
                self.applySkipRules(at: seconds)
                self.updateNowPlaying()
            }
        }
        NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
                                               object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                if self.stopAfterEpisode {
                    self.stopAfterEpisode = false
                    self.player?.pause()
                    self.isPlaying = false
                    self.persistCurrentProgress(force: true)
                    self.updateNowPlaying()
                    return
                }
                self.next()
            }
        }
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            Task { @MainActor in self.toggle() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            Task { @MainActor in self.toggle() }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            Task { @MainActor in self.next() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            Task { @MainActor in self.previous() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] e in
            guard let self, let ev = e as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let target = ev.positionTime
            Task { @MainActor in self.seek(to: target) }
            return .success
        }
    }

    private func updateNowPlaying() {
        guard let book, let ep = currentEpisode else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: ep.title.isEmpty ? book.title : ep.title,
            MPMediaItemPropertyAlbumTitle: book.title,
            MPMediaItemPropertyArtist: book.artist.isEmpty ? book.author : book.artist,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(rate) : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue
        ]
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}

// MARK: - 播放中转文件（**不是缓存**）

/// 给「CDN 强制要请求头」的音频用（例如有听网：不带 `Referer` 直接 HTTP 400）。
///
/// 为什么不直接用 AVPlayer 流式播：给 AVPlayer 带自定义请求头只能靠
/// `AVURLAssetHTTPHeaderFieldsKey`，那是**私有键、iOS 会忽略**，于是 CDN 拒播且静默失败。
///
/// 这不是「缓存」：
///   · 每换一集就清掉上一集的临时文件，磁盘占用只有当前这一集；
///   · **请求量不比在线播多** —— 一次 GET 拿整段，比 AVPlayer 流式可能发多次 range 请求还少；
///   · 不进「我的 → 缓存管理」的占用，也不参与离线播放（换集即删）。
enum PlaybackTemp {
    private static var dir: URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("play_tmp", isDirectory: true)
        if !FileManager.default.fileExists(atPath: d.path) {
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        return d
    }

    static func clear() {
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.removeItem(at: f)
        }
    }

    /// 带请求头取一集到临时文件；每次调用先清掉旧文件（只留当前这一集）
    static func fetch(_ remote: URL, headers: [String: String]) async throws -> URL {
        clear()
        var req = URLRequest(url: remote)
        req.setValue(HTTPClient.mobileUA, forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (tmp, resp) = try await URLSession.shared.download(for: req)
        if let http = resp as? HTTPURLResponse, !(http.statusCode == 200 || http.statusCode == 206) {
            throw SourceError.http(http.statusCode, remote.absoluteString)
        }
        let ext = remote.pathExtension.isEmpty ? "audio" : remote.pathExtension
        let dest = dir.appendingPathComponent("now." + ext)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
        return dest
    }
}

// MARK: - 收藏 / 历史 / 进度（本地持久化）

@MainActor
final class LibraryStore: ObservableObject {
    static let shared = LibraryStore()

    struct HistoryEntry: Codable, Identifiable {
        var id: String { book.bookURL }
        var book: Book
        var episodeIndex: Int
        var episodeTitle: String
        var episodeURL: String
        var position: Double
        var duration: Double
        var updatedAt: Date

        enum CodingKeys: String, CodingKey {
            case book, episodeIndex, episodeTitle, episodeURL, position, duration, updatedAt
        }

        init(
            book: Book,
            episodeIndex: Int,
            episodeTitle: String,
            episodeURL: String = "",
            position: Double = 0,
            duration: Double = 0,
            updatedAt: Date = Date()
        ) {
            self.book = book
            self.episodeIndex = episodeIndex
            self.episodeTitle = episodeTitle
            self.episodeURL = episodeURL
            self.position = position
            self.duration = duration
            self.updatedAt = updatedAt
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            book = try c.decode(Book.self, forKey: .book)
            episodeIndex = try c.decode(Int.self, forKey: .episodeIndex)
            episodeTitle = try c.decodeIfPresent(String.self, forKey: .episodeTitle) ?? ""
            episodeURL = try c.decodeIfPresent(String.self, forKey: .episodeURL) ?? ""
            position = try c.decodeIfPresent(Double.self, forKey: .position) ?? 0
            duration = try c.decodeIfPresent(Double.self, forKey: .duration) ?? 0
            updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        }

        /// 展示用进度摘要，例如「第 3 集 · 10:01」或「第 3 集 · 10:01 / 25:30」
        var progressSummary: String {
            let epLabel = episodeTitle.isEmpty ? "第 \(episodeIndex + 1) 集" : "第 \(episodeIndex + 1) 集 · \(episodeTitle)"
            guard position > 1 else { return epLabel }
            if duration > 1 {
                return "\(epLabel)（\(formatPlaybackTime(position)) / \(formatPlaybackTime(duration))）"
            }
            return "\(epLabel)（\(formatPlaybackTime(position))）"
        }
    }

    @Published private(set) var favorites: [Book] = []
    @Published private(set) var history: [HistoryEntry] = []

    private let favKey = "fav_books_v1"
    private let hisKey = "history_v1"
    private var lastProgressPersistAt = Date.distantPast

    var lastPlayed: HistoryEntry? { history.first }

    init() { load() }

    func entry(for bookURL: String) -> HistoryEntry? {
        history.first { $0.book.bookURL == bookURL }
    }

    func isFavorite(_ book: Book) -> Bool { favorites.contains { $0.bookURL == book.bookURL } }

    func toggleFavorite(_ book: Book) {
        if let i = favorites.firstIndex(where: { $0.bookURL == book.bookURL }) { favorites.remove(at: i) }
        else { favorites.insert(book, at: 0) }
        save()
    }

    func markPlayed(
        book: Book,
        episode: Int,
        title: String,
        episodeURL: String = "",
        position: Double = 0,
        duration: Double = 0
    ) {
        let safePos = position.isFinite ? max(0, position) : 0
        let safeDur = duration.isFinite ? max(0, duration) : 0
        if let i = history.firstIndex(where: { $0.book.bookURL == book.bookURL }) {
            history[i].episodeIndex = episode
            history[i].episodeTitle = title
            if !episodeURL.isEmpty { history[i].episodeURL = episodeURL }
            history[i].position = safePos
            if safeDur > 0 || safePos == 0 { history[i].duration = safeDur }
            history[i].updatedAt = Date()
            let e = history.remove(at: i)
            history.insert(e, at: 0)
        } else {
            history.insert(
                HistoryEntry(
                    book: book,
                    episodeIndex: episode,
                    episodeTitle: title,
                    episodeURL: episodeURL,
                    position: safePos,
                    duration: safeDur,
                    updatedAt: Date()
                ),
                at: 0
            )
        }
        if history.count > 200 { history = Array(history.prefix(200)) }
        lastProgressPersistAt = Date()
        save()
    }

    func updateProgress(
        bookURL: String,
        episodeIndex: Int,
        episodeTitle: String,
        episodeURL: String,
        position: Double,
        duration: Double,
        forceSave: Bool = false
    ) {
        let now = Date()
        // 非强制保存时每 5 秒才更新一次 @Published history 并落盘，避免每秒触发全 App 视图重绘导致长目录卡顿
        guard forceSave || now.timeIntervalSince(lastProgressPersistAt) >= 5.0 else { return }
        guard let i = history.firstIndex(where: { $0.book.bookURL == bookURL }) else { return }
        let safePos = position.isFinite ? max(0, position) : 0
        let safeDur = duration.isFinite ? max(0, duration) : 0
        history[i].episodeIndex = episodeIndex
        if !episodeTitle.isEmpty { history[i].episodeTitle = episodeTitle }
        if !episodeURL.isEmpty { history[i].episodeURL = episodeURL }
        history[i].position = safePos
        if safeDur > 0 { history[i].duration = safeDur }
        history[i].updatedAt = now
        lastProgressPersistAt = now
        save()
    }

    func clearHistory() { history = []; save() }

    func clearFavorites() { favorites = []; save() }

    private func save() {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        if let d = try? enc.encode(favorites) { UserDefaults.standard.set(d, forKey: favKey) }
        if let d = try? enc.encode(history) { UserDefaults.standard.set(d, forKey: hisKey) }
    }

    private func load() {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        if let d = UserDefaults.standard.data(forKey: favKey), let v = try? dec.decode([Book].self, from: d) { favorites = v }
        if let d = UserDefaults.standard.data(forKey: hisKey), let v = try? dec.decode([HistoryEntry].self, from: d) { history = v }
    }
}
