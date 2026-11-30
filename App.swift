import SwiftUI
import AVFoundation
import MobileVLCKit

// MARK: - Models
struct Category: Identifiable, Hashable { let id: String; let name: String }
enum Kind { case live, movie }
struct Channel: Identifiable, Hashable {
    let id: String
    let name: String
    let category: String
    var kind: Kind = .live
    var ext: String? = nil
    var directURL: URL? = nil
}
struct Account { var server = ""; var user = ""; var pass = ""; var m3u = "" }
struct Track: Identifiable, Hashable { let id: Int32; let name: String }

enum AspectMode: String, CaseIterable, Identifiable {
    case fit, fill, stretch, r169, r43
    var id: String { rawValue }
    var title: String {
        switch self {
        case .fit: return "ملائم"
        case .fill: return "تعبئة"
        case .stretch: return "تمديد"
        case .r169: return "16:9"
        case .r43: return "4:3"
        }
    }
    var next: AspectMode {
        let all = AspectMode.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

private let vodExts: Set<String> = ["mp4", "mkv", "avi", "mov", "m4v", "wmv", "webm", "mpg", "mpeg"]
private func isLiveURL(_ u: URL) -> Bool { !vodExts.contains(u.pathExtension.lowercased()) }

// MARK: - Xtream Codes / M3U
struct XtreamError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct XtreamClient {
    let acc: Account

    var isM3U: Bool { !acc.m3u.trimmingCharacters(in: .whitespaces).isEmpty }

    private var base: String {
        var b = acc.server.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !b.isEmpty && !b.contains("://") { b = "http://" + b }
        return b
    }
    private func s(_ v: Any?) -> String { v.map { "\($0)" } ?? "" }
    private func enc(_ x: String) -> String { x.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? x }

    private func fetch(_ action: String?) async throws -> Any {
        guard var comps = URLComponents(string: base + "/player_api.php") else {
            throw XtreamError(message: "رابط السيرفر غلط")
        }
        var items = [URLQueryItem(name: "username", value: acc.user),
                     URLQueryItem(name: "password", value: acc.pass)]
        if let a = action { items.append(URLQueryItem(name: "action", value: a)) }
        comps.queryItems = items
        guard let url = comps.url else { throw XtreamError(message: "رابط غلط") }
        var req = URLRequest(url: url)
        req.timeoutInterval = 40
        req.setValue("VLC/3.0.20 LibVLC/3.0.20", forHTTPHeaderField: "User-Agent")
        let (data, _) = try await URLSession.shared.data(for: req)
        do { return try JSONSerialization.jsonObject(with: data) }
        catch { throw XtreamError(message: "السيرفر ما رجّع JSON صحيح (تأكد من الرابط والبيانات)") }
    }

    func loadLive() async throws -> ([Category], [Channel]) {
        if isM3U { return try await loadM3U() }
        let info = try await fetch(nil)
        guard let d = info as? [String: Any], let ui = d["user_info"] as? [String: Any] else {
            throw XtreamError(message: "رد غير متوقع من السيرفر")
        }
        if s(ui["auth"]) == "0" { throw XtreamError(message: "بيانات الدخول غلط") }
        let rawCats = try await fetch("get_live_categories") as? [[String: Any]] ?? []
        let rawChans = try await fetch("get_live_streams") as? [[String: Any]] ?? []
        let cats = rawCats.map { Category(id: s($0["category_id"]), name: s($0["category_name"])) }
        let chans = rawChans.map { Channel(id: s($0["stream_id"]), name: s($0["name"]), category: s($0["category_id"])) }
        return (cats, chans)
    }

    func loadMovies() async throws -> ([Category], [Channel]) {
        let rawCats = try await fetch("get_vod_categories") as? [[String: Any]] ?? []
        let rawVod = try await fetch("get_vod_streams") as? [[String: Any]] ?? []
        let cats = rawCats.map { Category(id: s($0["category_id"]), name: s($0["category_name"])) }
        let vod = rawVod.map { r -> Channel in
            let e = s(r["container_extension"])
            return Channel(id: s(r["stream_id"]), name: s(r["name"]), category: s(r["category_id"]),
                           kind: .movie, ext: e.isEmpty ? "mp4" : e)
        }
        return (cats, vod)
    }

    private func loadM3U() async throws -> ([Category], [Channel]) {
        guard let url = URL(string: acc.m3u.trimmingCharacters(in: .whitespaces)) else {
            throw XtreamError(message: "رابط M3U غلط")
        }
        let (data, _) = try await URLSession.shared.data(from: url)
        let text = String(decoding: data, as: UTF8.self)
        var chans: [Channel] = []
        var groups: [String] = []
        var name = "", group = "—"
        for raw in text.split(whereSeparator: \.isNewline) {
            let l = raw.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("#EXTINF") {
                name = l.components(separatedBy: ",").last ?? ""
                if let r = l.range(of: "group-title=\""),
                   let e = l[r.upperBound...].firstIndex(of: "\"") {
                    group = String(l[r.upperBound..<e])
                } else { group = "—" }
            } else if !l.hasPrefix("#"), !l.isEmpty, let u = URL(string: l), u.scheme != nil {
                chans.append(Channel(id: "m\(chans.count)", name: name, category: group, directURL: u))
                if !groups.contains(group) { groups.append(group) }
            }
        }
        return (groups.map { Category(id: $0, name: $0) }, chans)
    }

    /// قائمة روابط (الأول ثم البديل) عشان لو فشلت صيغة تجرب الثانية تلقائياً
    func urls(for c: Channel, pref: String) -> [URL] {
        if let u = c.directURL { return [u] }
        let u = enc(acc.user), p = enc(acc.pass)
        if c.kind == .movie {
            return [URL(string: "\(base)/movie/\(u)/\(p)/\(c.id).\(c.ext ?? "mp4")")].compactMap { $0 }
        }
        let order = pref == "m3u8" ? ["m3u8", "ts"] : ["ts", "m3u8"]
        return order.compactMap { URL(string: "\(base)/live/\(u)/\(p)/\(c.id).\($0)") }
    }
}

// MARK: - VLC
struct VLCView: UIViewRepresentable {
    let player: VLCMediaPlayer
    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .black
        player.drawable = v
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// مشغّل واحد مع إعادة محاولة تلقائية وتبديل الصيغة عند الفشل
@MainActor
final class Engine {
    let player = VLCMediaPlayer()
    var audioOnly = false
    var cache = 3000
    private(set) var attempt = 0
    private(set) var gaveUp = false
    private var urls: [URL] = []
    private var live = true
    private var want = false
    private var started = Date.distantPast

    func play(_ urls: [URL], live: Bool) {
        self.urls = urls
        self.live = live
        attempt = 0
        gaveUp = false
        want = !urls.isEmpty
        launch()
    }

    private func launch() {
        guard want else { return }
        if attempt >= urls.count * 3 {
            want = false; gaveUp = true; player.stop(); return
        }
        let url = urls[attempt % urls.count]
        attempt += 1
        player.stop()
        let m = VLCMedia(url: url)
        m.addOptions(["network-caching": String(cache), "adaptive-logic": "highest", "http-reconnect": "1"])
        if audioOnly { m.addOption(":no-video") }
        player.media = m
        player.play()
        started = Date()
    }

    func stop() {
        want = false; gaveUp = false; urls = []; attempt = 0
        player.stop()
        player.media = nil
    }

    func tick() {
        guard want else { return }
        let st = player.state
        switch st {
        case .opening, .buffering, .paused:
            return
        case .playing:
            if Date().timeIntervalSince(started) > 8 { attempt = 0 }
            return
        default:
            break
        }
        if Date().timeIntervalSince(started) < 6 { return }
        if st == .ended && !live { return }
        launch()
    }
}

@MainActor
final class PlayerModel: ObservableObject {
    let v = Engine()   // الصورة (+ صوتها الأصلي)
    let c = Engine()   // التعليق: صوت فقط
    var video: VLCMediaPlayer { v.player }

    @Published var videoName = ""
    @Published var commentaryName: String? = nil
    @Published var videoVolume: Double = 1 { didSet { applyVolumes() } }     // 0...2 (حتى 200%)
    @Published var commentVolume: Double = 1 { didSet { applyVolumes() } }
    @Published var delayMs = 0
    @Published var stats = "—"
    @Published var vTracks: [Track] = []
    @Published var aTracks: [Track] = []
    @Published var sTracks: [Track] = []
    @Published var aspect: AspectMode = .fit { didSet { applyAspect() } }
    @Published var cacheV = 3000 { didSet { v.cache = cacheV } }
    @Published var cacheC = 3000 { didSet { c.cache = cacheC } }

    var viewSize: CGSize = .zero
    private var lastVideoSize: CGSize = .zero
    private var timer: Timer?

    init() {
        c.audioOnly = true
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    // MARK: التشغيل
    func playVideo(_ urls: [URL], name: String, live: Bool) {
        videoName = name
        v.play(urls, live: live)
        applyVolumes()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.applyVolumes(); self?.applyAspect()
        }
    }

    func playCommentary(_ urls: [URL], name: String, live: Bool = true) {
        commentaryName = name
        delayMs = 0
        c.player.currentAudioPlaybackDelay = 0
        c.play(urls, live: live)
        applyVolumes()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.applyVolumes() }
    }

    func stopCommentary() { c.stop(); commentaryName = nil }
    func stopAll() { v.stop(); c.stop(); commentaryName = nil; videoName = ""; stats = "—" }

    func togglePause() {
        if video.isPlaying { video.pause(); c.player.pause() }
        else { video.play(); if commentaryName != nil { c.player.play() } }
    }

    // MARK: الصوت والمزامنة
    private func applyVolumes() {
        video.audio.volume = Int32(videoVolume * 100)
        c.player.audio.volume = Int32(commentVolume * 100)
    }

    /// موجب = يؤخّر التعليق (لو التعليق أسرع من الصورة)، سالب = يقدّمه
    func nudge(ms: Int) {
        delayMs = max(-30000, min(30000, delayMs + ms))
        c.player.currentAudioPlaybackDelay = delayMs * 1000   // ميكروثانية
    }
    func resetDelay() { delayMs = 0; c.player.currentAudioPlaybackDelay = 0 }

    // MARK: الجودة / الصوت / الترجمة
    func setVideo(_ i: Int32) { video.currentVideoTrackIndex = i }
    func setAudio(_ i: Int32) { video.currentAudioTrackIndex = i }
    func setSub(_ i: Int32) { video.currentVideoSubTitleIndex = i }

    // MARK: ملء الشاشة / التمديد
    func applyAspect() {
        let p = video
        func put(_ aspect: String?, crop: String?) {
            if let a = aspect { a.withCString { p.videoAspectRatio = UnsafeMutablePointer(mutating: $0) } }
            else { p.videoAspectRatio = nil }
            if let c = crop { c.withCString { p.videoCropGeometry = UnsafeMutablePointer(mutating: $0) } }
            else { p.videoCropGeometry = nil }
        }
        let w = Int(viewSize.width), h = Int(viewSize.height)
        switch aspect {
        case .fit: put(nil, crop: nil)
        case .fill: if w > 0 && h > 0 { put(nil, crop: "\(w):\(h)") }
        case .stretch: if w > 0 && h > 0 { put("\(w):\(h)", crop: nil) }
        case .r169: put("16:9", crop: nil)
        case .r43: put("4:3", crop: nil)
        }
    }

    // MARK: متابعة الحالة
    private func conv(_ names: [Any]?, _ idx: [Any]?) -> [Track] {
        guard let n = names as? [String], let i = idx as? [NSNumber], n.count == i.count else { return [] }
        return zip(i, n).map { Track(id: $0.int32Value, name: $1 == "Disable" ? "إيقاف" : $1) }
    }

    private func fps() -> Double? {
        guard let infos = video.media?.tracksInformation as? [[String: Any]] else { return nil }
        for t in infos where (t["type"] as? String) == "video" {
            let n = (t["frame-rate"] as? NSNumber)?.doubleValue ?? 0
            let d = (t["frame-rate-den"] as? NSNumber)?.doubleValue ?? 1
            if n > 0 && d > 0 { return n / d }
        }
        return nil
    }

    private func refresh() {
        v.tick(); c.tick()
        if v.gaveUp { stats = "فشل التشغيل ✕"; return }
        let st = video.state
        let s = video.videoSize
        var parts: [String] = []
        if s.width > 0 { parts.append("\(Int(s.width))×\(Int(s.height))") }
        if let f = fps(), f > 0 { parts.append(String(format: "%.0ffps", f)) }
        if st == .opening || st == .buffering { parts.append("تحميل…") }
        if v.attempt > 1 && st != .playing { parts.append("محاولة \(v.attempt)") }
        stats = parts.isEmpty ? "—" : parts.joined(separator: " · ")
        if s != lastVideoSize { lastVideoSize = s; applyAspect() }

        let vt = conv(video.videoTrackNames, video.videoTrackIndexes)
        if vt != vTracks { vTracks = vt }
        let at = conv(video.audioTrackNames, video.audioTrackIndexes)
        if at != aTracks { aTracks = at }
        let stt = conv(video.videoSubTitlesNames, video.videoSubTitlesIndexes)
        if stt != sTracks { sTracks = stt }
    }
}

// MARK: - الدوران
func rotate(_ mask: UIInterfaceOrientationMask) {
    guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
    scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
}

// MARK: - الواجهة
enum Tab: Hashable { case live, movies, url }

struct RootView: View {
    @AppStorage("server") private var server = ""
    @AppStorage("user") private var user = ""
    @AppStorage("pass") private var pass = ""
    @AppStorage("m3u") private var m3u = ""
    @AppStorage("ext") private var ext = "ts"

    @State private var liveCats: [Category] = []
    @State private var live: [Channel] = []
    @State private var movieCats: [Category] = []
    @State private var movies: [Channel] = []
    @State private var moviesLoaded = false
    @State private var loaded = false
    @State private var busy = false
    @State private var errText = ""
    @State private var query = ""
    @State private var cat = ""
    @State private var tab: Tab = .live
    @State private var direct = ""
    @State private var directErr = ""
    @State private var showUI = true
    @State private var showMix = false
    @StateObject private var pm = PlayerModel()

    private var acc: Account { Account(server: server, user: user, pass: pass, m3u: m3u) }
    private var client: XtreamClient { XtreamClient(acc: acc) }

    private var cats: [Category] { tab == .movies ? movieCats : liveCats }
    private var items: [Channel] {
        let src = tab == .movies ? movies : live
        return src.filter { (cat.isEmpty || $0.category == cat) &&
                            (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) }
    }

    var body: some View {
        if loaded { mainView } else { NavigationStack { loginView.navigationTitle("Dotbhai IPTV").navigationBarTitleDisplayMode(.inline) } }
    }

    // MARK: تسجيل الدخول
    private var loginView: some View {
        Form {
            Section("Xtream Codes") {
                TextField("http://server:port", text: $server)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Username", text: $user)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Password", text: $pass)
                Picker("صيغة القنوات", selection: $ext) {
                    Text("TS (الأفضل للتوافق)").tag("ts")
                    Text("HLS (m3u8)").tag("m3u8")
                }
            }
            Section("أو رابط M3U (اختياري)") {
                TextField("https://...", text: $m3u)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            Section {
                Button(busy ? "جاري التحميل..." : "دخول") { Task { await login() } }.disabled(busy)
                Button("فتح بدون حساب (رابط مباشر فقط)") { loaded = true; tab = .url }
                if !errText.isEmpty { Text(errText).foregroundColor(.red).font(.footnote) }
            }
        }
    }

    // MARK: الشاشة الرئيسية (عمودي + أفقي/ملء الشاشة)
    private var mainView: some View {
        GeometryReader { geo in
            let land = geo.size.width > geo.size.height
            let vh = land ? geo.size.height : geo.size.width * 9 / 16
            VStack(spacing: 0) {
                videoArea(geo: geo, land: land)
                    .frame(width: geo.size.width, height: vh)
                if !land { lowerPane.frame(maxHeight: .infinity) }
            }
            .padding(.top, land ? 0 : geo.safeAreaInsets.top)
            .padding(.bottom, land ? 0 : geo.safeAreaInsets.bottom)
            .onAppear {
                pm.viewSize = CGSize(width: geo.size.width, height: vh); pm.applyAspect()
                UIApplication.shared.isIdleTimerDisabled = true
            }
            .onChange(of: geo.size) { _ in
                pm.viewSize = CGSize(width: geo.size.width, height: vh); pm.applyAspect()
            }
            .statusBarHidden(land)
            .persistentSystemOverlays(land ? .hidden : .automatic)
        }
        .background(Color.black)
        .ignoresSafeArea()
    }

    private func videoArea(geo: GeometryProxy, land: Bool) -> some View {
        ZStack {
            Color.black
            VLCView(player: pm.video)
            Color.clear.contentShape(Rectangle()).onTapGesture { showUI.toggle() }

            if land {
                if showUI {
                    VStack(spacing: 0) {
                        HStack {
                            Button { rotate(.portrait) } label: { Image(systemName: "xmark").padding(8) }
                            Text(pm.videoName).lineLimit(1).font(.subheadline)
                            Spacer()
                            Text(pm.stats).font(.caption.monospaced())
                        }
                        .padding(.horizontal, max(geo.safeAreaInsets.leading, 10))
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.55))
                        Spacer()
                        VStack(spacing: 8) {
                            if showMix { mixPanel.padding(10).background(.black.opacity(0.75)).cornerRadius(12) }
                            HStack {
                                toolbarButtons
                                Button { showMix.toggle() } label: { Label("دمج", systemImage: "mic.fill") }
                                    .buttonStyle(.bordered).font(.caption)
                            }
                        }
                        .padding(.horizontal, max(geo.safeAreaInsets.leading, 10))
                        .padding(.vertical, 8)
                        .background(.black.opacity(0.55))
                    }
                    .foregroundColor(.white)
                }
            } else {
                VStack {
                    HStack {
                        Text(pm.stats).font(.caption.monospaced())
                            .padding(4).background(.black.opacity(0.6)).cornerRadius(6)
                        Spacer()
                    }
                    Spacer()
                    HStack {
                        Spacer()
                        Button { rotate(.landscape) } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right").padding(8)
                                .background(.black.opacity(0.6)).clipShape(Circle())
                        }
                    }
                }
                .padding(6).foregroundColor(.white)
            }
        }
        .clipped()
    }

    private var toolbarButtons: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button { pm.togglePause() } label: { Image(systemName: "playpause.fill") }
                Button { pm.aspect = pm.aspect.next } label: { Label(pm.aspect.title, systemImage: "aspectratio") }
                Menu {
                    if pm.vTracks.isEmpty { Text("لا يوجد") }
                    ForEach(pm.vTracks) { t in Button(t.name) { pm.setVideo(t.id) } }
                } label: { Label("الجودة", systemImage: "slider.horizontal.3") }
                Menu {
                    if pm.aTracks.isEmpty { Text("لا يوجد") }
                    ForEach(pm.aTracks) { t in Button(t.name) { pm.setAudio(t.id) } }
                } label: { Label("الصوت", systemImage: "speaker.wave.2") }
                Menu {
                    if pm.sTracks.isEmpty { Text("لا يوجد") }
                    ForEach(pm.sTracks) { t in Button(t.name) { pm.setSub(t.id) } }
                } label: { Label("ترجمة", systemImage: "captions.bubble") }
            }
            .buttonStyle(.bordered).font(.caption)
        }
    }

    private var mixPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(pm.commentaryName.map { "🎙 التعليق: \($0)" } ?? "اختر قناة تعليق بزر 🎙 من القائمة")
                .font(.caption).lineLimit(1)
            HStack {
                Text("الأصلي").font(.caption).frame(width: 52, alignment: .leading)
                Slider(value: $pm.videoVolume, in: 0...2)
                Text("\(Int(pm.videoVolume * 100))%").font(.caption2).frame(width: 40)
            }
            HStack {
                Text("التعليق").font(.caption).frame(width: 52, alignment: .leading)
                Slider(value: $pm.commentVolume, in: 0...2)
                Text("\(Int(pm.commentVolume * 100))%").font(.caption2).frame(width: 40)
            }
            HStack(spacing: 6) {
                Text("مزامنة").font(.caption)
                ForEach([-1.0, -0.2, 0.2, 1.0], id: \.self) { d in
                    Button(String(format: "%+.1f", d)) { pm.nudge(ms: Int(d * 1000)) }
                        .buttonStyle(.bordered).font(.caption)
                }
                Button("0") { pm.resetDelay() }.buttonStyle(.bordered).font(.caption)
                Text("\(pm.delayMs)ms").font(.caption2)
                Spacer()
                Button("إيقاف") { pm.stopCommentary() }.buttonStyle(.bordered).tint(.red).font(.caption)
            }
            DisclosureGroup("متقدم: حجم البفر (يُطبَّق عند فتح القناة)") {
                Stepper("بفر الصورة \(pm.cacheV)ms", value: $pm.cacheV, in: 500...20000, step: 500).font(.caption)
                Stepper("بفر التعليق \(pm.cacheC)ms", value: $pm.cacheC, in: 500...20000, step: 500).font(.caption)
            }.font(.caption)
        }
    }

    // MARK: الجزء السفلي (عمودي)
    private var lowerPane: some View {
        VStack(spacing: 8) {
            toolbarButtons.padding(.horizontal).padding(.top, 8)
            DisclosureGroup("🎙 دمج الصوت وضبطه") { mixPanel.padding(.top, 4) }
                .padding(.horizontal)

            Picker("", selection: $tab) {
                Text("مباشر").tag(Tab.live)
                if !client.isM3U && !server.isEmpty { Text("أفلام").tag(Tab.movies) }
                Text("رابط").tag(Tab.url)
            }
            .pickerStyle(.segmented).padding(.horizontal)
            .onChange(of: tab) { _ in
                cat = ""
                Task { await loadMoviesIfNeeded() }
            }

            if tab == .url { urlPane } else { listPane }
        }
        .background(Color(.systemBackground))
    }

    private var listPane: some View {
        VStack(spacing: 6) {
            HStack {
                Picker("القسم", selection: $cat) {
                    Text("الكل").tag("")
                    ForEach(cats) { Text($0.name).tag($0.id) }
                }.pickerStyle(.menu)
                TextField("بحث...", text: $query)
                    .textFieldStyle(.roundedBorder).textInputAutocapitalization(.never)
                Button("خروج") {
                    pm.stopAll(); loaded = false; moviesLoaded = false
                    UIApplication.shared.isIdleTimerDisabled = false
                }
            }.padding(.horizontal)

            List(Array(items.prefix(300))) { c in
                HStack {
                    Text(c.name).lineLimit(1)
                    Spacer()
                    Button("▶") { playV(c) }.buttonStyle(.borderless)
                    Button("🎙") { playC(c) }.buttonStyle(.borderless)
                }
            }.listStyle(.plain)

            if items.count > 300 { Text("يعرض 300 من \(items.count) — استخدم البحث").font(.caption2).foregroundColor(.secondary) }
        }
    }

    private var urlPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("أي رابط: http / https / rtmp / rtsp / udp / mms / ملفات mp4 mkv ts m3u8 وغيرها")
                .font(.caption).foregroundColor(.secondary)
            TextField("الصق الرابط هنا", text: $direct)
                .textFieldStyle(.roundedBorder).keyboardType(.URL)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            HStack {
                Button("▶ صورة") { playDirect(commentary: false) }.buttonStyle(.borderedProminent)
                Button("🎙 تعليق") { playDirect(commentary: true) }.buttonStyle(.bordered)
            }
            if !directErr.isEmpty { Text(directErr).foregroundColor(.red).font(.footnote) }
            Spacer()
        }.padding()
    }

    // MARK: منطق
    private func playV(_ c: Channel) {
        let u = client.urls(for: c, pref: ext)
        guard let first = u.first else { return }
        pm.playVideo(u, name: c.name, live: c.kind == .live && isLiveURL(first))
    }
    private func playC(_ c: Channel) {
        let u = client.urls(for: c, pref: ext)
        guard let first = u.first else { return }
        pm.playCommentary(u, name: c.name, live: c.kind == .live && isLiveURL(first))
    }
    private func playDirect(commentary: Bool) {
        let t = direct.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: t), u.scheme != nil else { directErr = "رابط غير صالح"; return }
        directErr = ""
        if commentary { pm.playCommentary([u], name: u.host ?? t, live: isLiveURL(u)) }
        else { pm.playVideo([u], name: u.host ?? t, live: isLiveURL(u)) }
    }

    private func login() async {
        busy = true; errText = ""
        do {
            let r = try await client.loadLive()
            liveCats = r.0; live = r.1; moviesLoaded = false; tab = .live; loaded = true
        } catch {
            errText = error.localizedDescription
        }
        busy = false
    }

    private func loadMoviesIfNeeded() async {
        guard tab == .movies, !moviesLoaded, !client.isM3U else { return }
        moviesLoaded = true
        do {
            let r = try await client.loadMovies()
            movieCats = r.0; movies = r.1
        } catch {
            moviesLoaded = false
            errText = error.localizedDescription
        }
    }
}

@main
struct DotbhaiIPTVApp: App {
    var body: some Scene {
        WindowGroup { RootView().preferredColorScheme(.dark) }
    }
}
