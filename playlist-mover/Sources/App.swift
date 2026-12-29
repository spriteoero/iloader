import AuthenticationServices
import CryptoKit
import Security
import SwiftUI

struct Web: Transport {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (d, r) = try await URLSession.shared.data(for: request)
        guard let r = r as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (d, r)
    }
}

enum Keychain {
    static let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "playlistmover", kSecAttrAccount as String: "spotify"]
    static func save(_ t: Token?) {
        SecItemDelete(base as CFDictionary)
        guard let t, let d = try? JSONEncoder().encode(t) else { return }
        SecItemAdd(base.merging([kSecValueData as String: d, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { a, _ in a } as CFDictionary, nil)
    }
    static func load() -> Token? {
        var out: CFTypeRef?
        SecItemCopyMatching(base.merging([kSecReturnData as String: true]) { a, _ in a } as CFDictionary, &out)
        return (out as? Data).flatMap { try? JSONDecoder().decode(Token.self, from: $0) }
    }
}

final class Login: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? ASPresentationAnchor()
    }
    static func random() -> String {
        var b = [UInt8](repeating: 0, count: 48)
        _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
        return url64(Data(b))
    }
    static func url64(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    @MainActor func start(_ clientID: String) async throws -> Token {
        let verifier = Self.random(), state = Self.random()
        let url = URL(string: "https://accounts.spotify.com/authorize?" + Spotify.form([
            "response_type": "code", "client_id": clientID, "scope": Spotify.scope, "redirect_uri": Spotify.redirect, "state": state,
            "code_challenge_method": "S256", "code_challenge": Self.url64(Data(SHA256.hash(data: Data(verifier.utf8))))]))!
        let back: URL = try await withCheckedThrowingContinuation { c in
            let s = ASWebAuthenticationSession(url: url, callbackURLScheme: "playlistmover") { u, e in
                if let u { c.resume(returning: u) } else { c.resume(throwing: e ?? Problem(text: "로그인이 닫혔어요.")) }
            }
            s.presentationContextProvider = self
            session = s
            if !s.start() { c.resume(throwing: Problem(text: "로그인 화면을 열지 못했어요.")) }
        }
        let q = URLComponents(url: back, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ n: String) -> String? { q.first { $0.name == n }?.value }
        guard value("state") == state, let code = value("code") else { throw Problem(text: "로그인이 안 됐어요. \(value("error") ?? "")") }
        return try await Spotify.requestToken(clientID: clientID, values: ["grant_type": "authorization_code", "code": code,
                                              "redirect_uri": Spotify.redirect, "code_verifier": verifier], net: Web())
    }
}

@MainActor
final class Model: ObservableObject {
    @Published var lists: [SourcePlaylist] = Files.read([SourcePlaylist].self, Files.library) ?? []
    @Published var progress: Progress = Files.read(Progress.self, Files.progress) ?? Progress()
    @Published var chosen: Set<String> = []
    @Published var clientID = UserDefaults.standard.string(forKey: "clientID") ?? "" { didSet { UserDefaults.standard.set(clientID, forKey: "clientID") } }
    @Published var token = Keychain.load() { didSet { Keychain.save(token) } }
    @Published var status = ""
    @Published var wait = 0
    @Published var error: String?
    @Published var notice: String?
    @Published var stays = false   // runs on behind other apps
    @Published var busy = false
    private var task: Task<Void, Never>?
    private let login = Login()
    private let stay = Stay()

    init() {
        #if DEMO
        let words = ProcessInfo.processInfo.arguments
        if words.contains("beat") { if words.contains("stay") { stay.start() }; Demo.beat(stay) }
        lists = Demo.lists; progress = Demo.progress; chosen = ["1", "2", "3"]; token = Token(access: "", refresh: "", until: .distantFuture)
        #endif
    }

    var cleanID: String { clientID.trimmingCharacters(in: .whitespacesAndNewlines) }
    var left: [SourcePlaylist] { lists.filter { chosen.contains($0.id) && progress.lists[$0.id]?.done != true } }

    private func work(_ body: @escaping () async throws -> Void) {
        busy = true; error = nil; notice = nil; UIApplication.shared.isIdleTimerDisabled = true
        task = Task {
            do { try await body() } catch is CancellationError {} catch let e as ASWebAuthenticationSessionError where e.code == .canceledLogin {} catch { self.error = error.localizedDescription }
            busy = false; stays = false; status = ""; wait = 0; UIApplication.shared.isIdleTimerDisabled = false
        }
    }
    func stop() { task?.cancel() }

    func read() {
        work { [self] in
            guard await LibraryReader.allowed() else { throw Problem(text: "설정 → 플리 이사에서 ‘미디어 및 Apple Music’을 켜 주세요.") }
            let found = await LibraryReader.read { self.status = $0 }
            guard !found.isEmpty else { throw Problem(text: "보관함에서 플리를 찾지 못했어요. 음악 앱에 플리가 보이는지 확인해 주세요.") }
            lists = found; Files.write(found, Files.library)
        }
    }
    func signIn() {
        work { [self] in
            guard cleanID.range(of: "^[0-9a-fA-F]{32}$", options: .regularExpression) != nil else { throw Problem(text: "Client ID는 영문과 숫자 32자리예요.") }
            token = try await login.start(cleanID)
        }
    }
    func move() {
        guard let token else { return }
        let todo = left
        work { [self] in
            stays = stay.start(); defer { stay.stop() }
            let s = client(token)
            let m = Mover(spotify: s, progress: progress, save: { p in
                Files.write(p, Files.progress)
                Task { @MainActor in self.progress = p }
            }, cover: { $0.coverFile.flatMap { try? Data(contentsOf: Files.covers.appendingPathComponent($0)) } })
            m.say = { t in Task { @MainActor in self.status = t } }
            do { try await m.run(todo) } catch let p as Problem where p.status == 400 && p.stopsEverything { self.token = nil; throw p }
        }
    }
    private func client(_ token: Token) -> Spotify {
        let s = Spotify(clientID: cleanID, token: token, net: Web())
        s.pace = 1
        s.saveToken = { t in Task { @MainActor in self.token = t } }
        s.waiting = { n in Task { @MainActor in self.wait = n } }
        return s
    }
    func tidy() {
        guard let token else { return }
        work { [self] in
            stays = stay.start(); defer { stay.stop() }
            let t = Tidy(spotify: client(token), progress: progress, save: { p in
                Files.write(p, Files.progress)
                Task { @MainActor in self.progress = p }
            }, cover: { $0.coverFile.flatMap { try? Data(contentsOf: Files.covers.appendingPathComponent($0)) } })
            t.say = { x in Task { @MainActor in self.status = x } }
            let r = try await t.run(lists)
            var text = "커버 \(r.covers)개를 넣고 설명 \(r.notes)개를 지웠어요."
            if !r.alone.isEmpty { text += "\n\nSpotify에서 같은 이름을 못 찾은 플리 \(r.alone.count)개: " + r.alone.joined(separator: ", ") }
            if !r.problems.isEmpty { text += "\n\n안 된 것 \(r.problems.count)개:\n" + r.problems.joined(separator: "\n") }
            notice = text
        }
    }
    func again(_ id: String) { progress.lists[id] = nil; Files.write(progress, Files.progress) }
}

struct Cover: View {
    let list: SourcePlaylist
    var body: some View {
        Group {
            if let f = list.coverFile, let i = UIImage(contentsOfFile: Files.covers.appendingPathComponent(f).path) { Image(uiImage: i).resizable().scaledToFill() }
            else { ZStack { Color(.tertiarySystemFill); Image(systemName: "music.note.list").foregroundStyle(.secondary) } }
        }.frame(width: 52, height: 52).clipShape(RoundedRectangle(cornerRadius: 6)).accessibilityHidden(true)
    }
}

struct Main: View {
    @StateObject var m = Model()
    @State private var help = false
    @State private var confirm = false
    @State private var confirmTidy = false
    @Environment(\.openURL) private var open

    var folders: [(String, [SourcePlaylist])] {
        Dictionary(grouping: m.lists.filter { !$0.folder.isEmpty }) { $0.folder.joined(separator: " › ") }.sorted { $0.key < $1.key }
    }
    var missing: [(SourcePlaylist, [Song])] { m.lists.compactMap { l in m.progress.lists[l.id].flatMap { $0.missing.isEmpty ? nil : (l, $0.missing) } } }

    var body: some View {
        NavigationStack {
            List {
                if let e = m.error { Section { Label(e, systemImage: "exclamationmark.triangle").foregroundStyle(.red) } }
                if let n = m.notice { Section { Text(n).textSelection(.enabled) } }
                spotify
                music
                if m.token != nil && !m.lists.isEmpty { tidy }
                if !m.lists.isEmpty { playlists }
                if !missing.isEmpty { NavigationLink("Spotify에 없는 곡 \(missing.reduce(0) { $0 + $1.1.count })개") { missingList } }
                if !folders.isEmpty { NavigationLink("폴더 정리표") { folderList } }
            }
            .navigationTitle("플리 이사")
            .safeAreaInset(edge: .bottom) { if m.token != nil && !m.lists.isEmpty || m.busy { bar } }
            .confirmationDialog("플리 \(m.left.count)개를 Spotify에 새로 만들까요?", isPresented: $confirm, titleVisibility: .visible) { Button("옮기기") { m.move() } }
        }
    }

    var spotify: some View {
        Section("Spotify") {
            if m.token != nil {
                HStack { Label("연결됨", systemImage: "checkmark.circle.fill").foregroundStyle(.green); Spacer(); Button("연결 끊기") { m.token = nil }.disabled(m.busy) }
            } else {
                DisclosureGroup("처음 한 번만 하는 준비", isExpanded: $help) {
                    Button("1. Spotify 개발자 페이지 열기") { open(URL(string: "https://developer.spotify.com/dashboard")!) }
                    Text("2. Create app을 누르고 이름과 설명에 아무거나 적어요. Web API를 체크해요.")
                    Button("3. 이 주소를 복사해서 Redirect URIs에 넣기\n\(Spotify.redirect)") { UIPasteboard.general.string = Spotify.redirect }
                    Text("4. 저장하고 나오는 Client ID를 아래에 붙여넣어요. Client secret은 필요 없어요.")
                }
                TextField("Client ID", text: $m.clientID).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Spotify 로그인") { m.signIn() }.disabled(m.busy || m.cleanID.isEmpty)
            }
        }
    }
    var music: some View {
        Section {
            Button(m.lists.isEmpty ? "애플뮤직 보관함 읽기" : "보관함 다시 읽기") { m.read() }.disabled(m.busy)
        } header: { Text("애플뮤직") } footer: {
            if !m.lists.isEmpty { Text("플리 \(m.lists.count)개, 커버 \(m.lists.filter { $0.coverFile != nil }.count)개를 이 아이폰에 저장했어요.") }
        }
    }
    var tidy: some View {
        Section {
            Button("커버 넣고 튠마이뮤직 설명 지우기") { confirmTidy = true }.disabled(m.busy)
                .confirmationDialog("이름이 같은 Spotify 플리의 커버를 애플뮤직 커버로 바꿀까요?", isPresented: $confirmTidy, titleVisibility: .visible) { Button("바꾸기") { m.tidy() } }
        } header: { Text("튠마이뮤직으로 이미 옮겼다면") } footer: { Text("곡은 건드리지 않아요. 설명은 튠마이뮤직이 적은 것만 지워요.") }
    }
    var playlists: some View {
        Section {
            HStack {
                Button("전체 선택") { m.chosen = Set(m.lists.map(\.id)) }
                Spacer()
                Button("커버 있는 것만") { m.chosen = Set(m.lists.filter { $0.coverFile != nil }.map(\.id)) }
                Spacer()
                Button("해제") { m.chosen = [] }
            }.buttonStyle(.borderless).disabled(m.busy)
            ForEach(m.lists) { row($0) }
        } header: { Text("옮길 플리") }
    }
    func row(_ l: SourcePlaylist) -> some View {
        let e = m.progress.lists[l.id], on = m.chosen.contains(l.id)
        return Button { if on { m.chosen.remove(l.id) } else { m.chosen.insert(l.id) } } label: {
            HStack(spacing: 12) {
                Cover(list: l)
                VStack(alignment: .leading, spacing: 2) {
                    Text(l.name.isEmpty ? "이름 없는 플리" : l.name).foregroundStyle(.primary)
                    Text((l.folder.isEmpty ? "" : l.folder.joined(separator: " › ") + " · ") + "\(l.songs.count)곡").font(.footnote).foregroundStyle(.secondary)
                    if let p = e?.problem { Text(p).font(.footnote).foregroundStyle(.red) }
                    else if e?.done == true { Text("옮겼어요" + (e!.missing.isEmpty ? "" : " · \(e!.missing.count)곡 없음")).font(.footnote).foregroundStyle(.green) }
                }
                Spacer()
                Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.title3).foregroundStyle(on ? Color.accentColor : .secondary)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(m.busy).accessibilityAddTraits(on ? .isSelected : [])
        .swipeActions { if e != nil && !m.busy { Button("새로 옮기기") { m.again(l.id) } } }
    }
    var bar: some View {
        VStack(spacing: 8) {
            if m.busy {
                HStack { ProgressView(); Text(m.wait > 0 ? "Spotify가 \(m.wait)초 기다리래요" : m.status).lineLimit(2).font(.footnote); Spacer(); Button("멈추기") { m.stop() } }
                Text(m.stays ? "다른 앱을 쓰거나 화면을 꺼도 계속해요. 앱을 위로 밀어 끄지만 마세요." : "앱을 켜 두세요. 멈춰도 이어서 할 수 있어요.").font(.caption).foregroundStyle(.secondary)
            } else {
                Button { confirm = true } label: { Text(m.left.isEmpty ? "옮길 플리를 고르세요" : "\(m.left.count)개 Spotify로 옮기기").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(m.left.isEmpty)
            }
        }.padding().background(.bar)
    }
    var missingList: some View {
        List { ForEach(missing, id: \.0.id) { l, songs in Section(l.name) { ForEach(Array(songs.enumerated()), id: \.offset) { _, s in
            VStack(alignment: .leading) { Text(s.title); Text(s.artist).font(.footnote).foregroundStyle(.secondary) }.textSelection(.enabled) } } } }
            .navigationTitle("없는 곡")
            .toolbar { ShareLink(item: missing.map { l, s in "[\(l.name)]\n" + s.map { "\($0.title) - \($0.artist)" }.joined(separator: "\n") }.joined(separator: "\n\n")) }
    }
    var folderList: some View {
        List {
            Text("Spotify는 앱이 폴더를 만드는 걸 막아 놨어요. Spotify에서 폴더를 만들고 아래대로 넣으면 애플뮤직과 같아져요.").font(.footnote)
            ForEach(folders, id: \.0) { name, lists in Section(name) { ForEach(lists) { l in HStack { Cover(list: l); Text(l.name) } } } }
        }.navigationTitle("폴더 정리표")
    }
}

#if DEMO
@MainActor enum Demo {
    /// Adds a line to a file every second, to see whether the app runs on behind another one.
    static func beat(_ stay: Stay) {
        let f = URL.documentsDirectory.appendingPathComponent("beat.txt"); var all = ""
        Task { while true {
            all += "\(Int(Date().timeIntervalSince1970)) \(UIApplication.shared.applicationState.rawValue) \(stay.playing)\n"
            try? all.write(to: f, atomically: true, encoding: .utf8)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        } }
    }
    static let songs = [Song(title: "밤편지", artist: "아이유", album: "", seconds: 253), Song(title: "없는 곡", artist: "아무개", album: "", seconds: 100)]
    static let lists: [SourcePlaylist] = {
        try? FileManager.default.createDirectory(at: Files.covers, withIntermediateDirectories: true)
        return (1...7).map { i in
            let image = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 700)).image { c in
                UIColor(hue: CGFloat(i) / 7, saturation: 0.7, brightness: 0.8, alpha: 1).setFill(); c.fill(CGRect(x: 0, y: 0, width: 900, height: 700))
                UIColor.white.setFill(); c.cgContext.fillEllipse(in: CGRect(x: 250, y: 150, width: 400, height: 400))
            }
            let d = LibraryReader.squareJPEG(image)!
            precondition(!LibraryReader.flat(image) && UIImage(data: d)!.size == CGSize(width: 640, height: 640))
            if i != 5 { try? d.write(to: Files.covers.appendingPathComponent("\(i).jpg")) }
            return SourcePlaylist(id: "\(i)", name: ["새벽 감성", "운동할 때 듣는 아주 긴 이름의 플레이리스트입니다", "드라이브", "공부", "커버 없는 플리", "여름", "겨울"][i - 1],
                                  folder: i < 3 ? ["분위기"] : [], note: "", songs: songs, coverFile: i == 5 ? nil : "\(i).jpg")
        }
    }()
    static let progress: Progress = {
        var p = Progress(); p.lists["1"] = .init(target: "x", added: 1, coverDone: true, missing: [songs[1]], done: true)
        p.lists["3"] = .init(problem: "Spotify 오류 403: Forbidden"); return p
    }()
}
#endif

@main
struct PlaylistMoverApp: App { var body: some Scene { WindowGroup { Main() } } }
