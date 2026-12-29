import Foundation

// Everything here is plain Foundation, so the tests run it without a phone.

struct Song: Codable, Hashable {
    var title: String
    var artist: String
    var album: String
    var seconds: Double
    var key: String { Match.plain(title) + "|" + Match.plain(artist) + "|\(Int(seconds.rounded()))" }
}

struct SourcePlaylist: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var folder: [String]
    var note: String
    var songs: [Song]
    var coverFile: String?
}

struct Candidate: Hashable {
    var uri: String
    var title: String
    var artists: [String]
    var seconds: Double
}

// MARK: - Matching a song to a Spotify search result

enum Match {
    static let versions = ["live", "remix", "instrumental", "inst", "acoustic", "karaoke", "cover", "sped up", "slowed", "nightcore",
                           "8d", "demo", "tribute", "라이브", "리믹스", "노래방", "커버", "mr"]

    static func plain(_ text: String) -> String {
        let folded = text.precomposedStringWithCompatibilityMapping.lowercased().folding(options: .diacriticInsensitive, locale: nil)
            .precomposedStringWithCanonicalMapping
        let spaced = String(folded.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " })
        return spaced.split(separator: " ").joined(separator: " ")
    }

    /// The title without bracketed parts, "feat. …" and " - 2011 Remaster" endings.
    static func base(_ title: String) -> String {
        var t = title.replacingOccurrences(of: #"\s*[\(\[（【].*?[\)\]）】]"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"(?i)\s+(feat\.?|ft\.?|featuring|with)\s.*$"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s+[-–—]\s+.*$"#, with: "", options: .regularExpression)
        let result = t.trimmingCharacters(in: .whitespaces)
        return result.isEmpty ? title : result
    }

    static func artists(_ text: String) -> [String] {
        text.replacingOccurrences(of: #"(?i)\s*(,|&|、|/|\+|\bfeat\.?|\bft\.?|\bfeaturing\b|\bwith\b|\band\b|\bx\b)\s*"#, with: "\u{1}", options: .regularExpression)
            .split(separator: "\u{1}").map { plain(String($0)) }.filter { !$0.isEmpty }
    }

    static func marks(_ title: String) -> Set<String> {
        let padded = " " + plain(title) + " "
        return Set(versions.filter { padded.contains(" \($0) ") })
    }

    static func hasHangulOrKana(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) || (0x3040...0x30FF).contains($0.value) || (0x4E00...0x9FFF).contains($0.value) }
    }

    /// 0 means "not the same song".
    static func score(_ song: Song, _ c: Candidate, rank: Int) -> Double {
        let gap = song.seconds > 0 && c.seconds > 0 ? abs(song.seconds - c.seconds) : 4
        guard gap <= 20, marks(song.title) == marks(c.title) else { return 0 }

        let a = plain(song.title), b = plain(c.title), ab = plain(base(song.title)), bb = plain(base(c.title))
        var title = 0.0
        if !a.isEmpty, a == b { title = 1 } else if !ab.isEmpty, ab == bb { title = 0.85 }
        else if ab.count >= 2, bb.count >= 2, a.contains(bb) || b.contains(ab) { title = 0.5 }

        let mine = artists(song.artist), theirs = c.artists.map(plain), whole = plain(song.artist)
        let sameArtist = theirs.contains { t in
            !t.isEmpty && (t == whole || mine.contains(t) || mine.contains { $0.count > 2 && t.contains($0) } || (t.count > 2 && whole.contains(t)))
        } || mine.contains { m in theirs.contains { " \($0) ".contains(" \(m) ") } }
            || theirs.contains { !$0.isEmpty && " \(whole) ".contains(" \($0) ") }
        // 아이유 and IU are one artist in two scripts; the length then has to agree closely.
        let otherScript = hasHangulOrKana(song.artist) != hasHangulOrKana(c.artists.joined(separator: " "))
        let otherTitleScript = hasHangulOrKana(song.title) != hasHangulOrKana(c.title)

        let accepted = (sameArtist && title >= 0.85)
            || (sameArtist && title >= 0.5 && gap <= 3)
            || (sameArtist && otherTitleScript && gap <= 1.5 && rank < 3)
            || (!sameArtist && otherScript && title >= 0.85 && gap <= 2)
        guard accepted else { return 0 }
        return title * 4 + (sameArtist ? 3 : 0) + max(0, 3 - gap / 3) - Double(rank) * 0.05
    }

    static func best(_ song: Song, _ found: [Candidate]) -> Candidate? {
        found.enumerated().map { ($0.element, score(song, $0.element, rank: $0.offset)) }.filter { $0.1 > 0 }.max { $0.1 < $1.1 }?.0
    }

    static func queries(_ song: Song) -> [String] {
        let title = base(song.title), artist = artists(song.artist).first ?? ""
        var list: [String] = []
        for q in ["\(song.title) \(song.artist)", "\(title) \(artist)", title] {
            let q = String(q.trimmingCharacters(in: .whitespaces).prefix(200))
            if !q.isEmpty, !list.contains(q) { list.append(q) }
        }
        return list
    }
}

// MARK: - Spotify

struct Token: Codable { var access: String; var refresh: String; var until: Date }

struct Problem: LocalizedError {
    var text: String
    var status = 0
    /// Going on with the next playlist would only fail the same way.
    var stopsEverything = false
    var errorDescription: String? { text }
}

protocol Transport { func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) }

final class Spotify {
    static let redirect = "playlistmover://callback"
    static let scope = "playlist-read-private playlist-modify-public playlist-modify-private ugc-image-upload"

    let clientID: String
    let net: Transport
    var token: Token
    var saveToken: (Token) -> Void = { _ in }
    var waiting: (Int) -> Void = { _ in }
    var sleep: (Double) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }

    /// Seconds from one request to the next. Spotify shuts a new app out for a day when it asks too fast.
    var pace = 0.0
    private var last = Date.distantPast

    init(clientID: String, token: Token, net: Transport) { self.clientID = clientID; self.token = token; self.net = net }

    static func form(_ values: [String: String]) -> String {
        var ok = CharacterSet.alphanumerics; ok.insert(charactersIn: "-._~")
        return values.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: ok)!)" }.joined(separator: "&")
    }

    static func requestToken(clientID: String, values: [String: String], net: Transport) async throws -> Token {
        var r = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        r.httpBody = Data(form(values.merging(["client_id": clientID]) { a, _ in a }).utf8)
        let (data, response) = try await net.send(r)
        let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard response.statusCode == 200, let access = j["access_token"] as? String else {
            throw Problem(text: "Spotify 로그인이 안 됐어요: \(j["error_description"] as? String ?? "오류 \(response.statusCode)")", status: response.statusCode, stopsEverything: true)
        }
        return Token(access: access, refresh: j["refresh_token"] as? String ?? values["refresh_token"] ?? "",
                     until: Date().addingTimeInterval((j["expires_in"] as? Double ?? 3600) - 60))
    }

    func refresh() async throws {
        token = try await Self.requestToken(clientID: clientID, values: ["grant_type": "refresh_token", "refresh_token": token.refresh], net: net)
        saveToken(token)
    }

    /// `again` is false for requests that would add something twice if a lost answer were repeated.
    @discardableResult
    func call(_ method: String, _ path: String, query: [String: String] = [:], json: Any? = nil, jpeg: Data? = nil, again: Bool = true) async throws -> [String: Any] {
        var refreshed = false, tries = 0
        while true {
            try Task.checkCancellation()
            if Date() > token.until { try await refresh() }
            let early = pace - Date().timeIntervalSince(last)
            if early > 0 { try await sleep(early) }
            last = Date()
            var r = URLRequest(url: URL(string: "https://api.spotify.com/v1" + path + (query.isEmpty ? "" : "?" + Self.form(query)))!)
            r.httpMethod = method
            r.timeoutInterval = 30
            r.setValue("Bearer " + token.access, forHTTPHeaderField: "Authorization")
            if let json { r.httpBody = try JSONSerialization.data(withJSONObject: json); r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
            if let jpeg { r.httpBody = jpeg.base64EncodedData(); r.setValue("image/jpeg", forHTTPHeaderField: "Content-Type") }

            let data: Data, response: HTTPURLResponse
            do { (data, response) = try await net.send(r) } catch {
                if Task.isCancelled { throw CancellationError() }
                tries += 1
                if !again || tries > 3 { throw Problem(text: "인터넷 연결이 끊겼어요. 다시 누르면 이어서 해요.", stopsEverything: true) }
                try await sleep(pow(2, Double(tries))); continue
            }
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            switch response.statusCode {
            case 200..<300: return body
            case 401 where !refreshed: refreshed = true; try await refresh()
            case 429:
                let wait = Int(response.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 5
                tries += 1
                if wait > 120 || tries > 8 {
                    throw Problem(text: "Spotify가 요청이 많다고 잠시 막았어요. 약 \(max(1, (wait + 59) / 60))분 뒤에 다시 누르면 이어서 해요.", status: 429, stopsEverything: true)
                }
                waiting(wait); try await sleep(Double(wait) + 0.5); waiting(0)
            case 500...599 where again && tries < 4: tries += 1; try await sleep(pow(2, Double(tries)))
            default:
                let why = (body["error"] as? [String: Any])?["message"] as? String ?? String(decoding: data.prefix(200), as: UTF8.self)
                throw Problem(text: "Spotify 오류 \(response.statusCode): \(why)", status: response.statusCode, stopsEverything: response.statusCode == 401)
            }
        }
    }

    func search(_ text: String) async throws -> [Candidate] {
        let j = try await call("GET", "/search", query: ["q": text, "type": "track", "limit": "10"])
        return ((j["tracks"] as? [String: Any])?["items"] as? [Any] ?? []).compactMap { any in
            guard let t = any as? [String: Any], let uri = t["uri"] as? String, uri.hasPrefix("spotify:track:"), let name = t["name"] as? String else { return nil }
            return Candidate(uri: uri, title: name, artists: (t["artists"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String },
                             seconds: (t["duration_ms"] as? Double ?? 0) / 1000)
        }
    }

    func find(_ song: Song) async throws -> String? {
        for q in Match.queries(song) {
            if let hit = Match.best(song, try await search(q)) { return hit.uri }
        }
        return nil
    }
}

// MARK: - Moving, with progress on disk so it can stop anywhere and go on

struct Progress: Codable {
    struct Entry: Codable {
        var target: String?
        var added = 0
        var coverDone = false
        var missing: [Song] = []
        var done = false
        var problem: String?
    }
    var songs: [String: String] = [:]   // song key -> uri, "" when Spotify has none
    var lists: [String: Entry] = [:]
    var covered: [String]?              // Spotify playlists `Tidy` has given their cover; optional, as older files lack it
}

final class Mover {
    let spotify: Spotify
    var progress: Progress
    var save: (Progress) -> Void
    var cover: (SourcePlaylist) -> Data?
    var say: (String) -> Void = { _ in }

    init(spotify: Spotify, progress: Progress, save: @escaping (Progress) -> Void, cover: @escaping (SourcePlaylist) -> Data?) {
        self.spotify = spotify; self.progress = progress; self.save = save; self.cover = cover
    }

    func run(_ lists: [SourcePlaylist]) async throws {
        // Spotify puts the newest playlist on top, so going backwards keeps the order.
        for list in lists.reversed() where progress.lists[list.id]?.done != true {
            do { try await move(list) } catch is CancellationError { save(progress); throw CancellationError() } catch {
                progress.lists[list.id, default: .init()].problem = error.localizedDescription
                save(progress)
                if (error as? Problem)?.stopsEverything == true { throw error }
            }
        }
    }

    private func move(_ list: SourcePlaylist) async throws {
        var entry = progress.lists[list.id] ?? .init()
        entry.problem = nil
        var uris: [String] = [], missing: [Song] = []
        for (n, song) in list.songs.enumerated() {
            say("\(list.name): 곡 찾는 중 \(n + 1)/\(list.songs.count)")
            if progress.songs[song.key] == nil {
                progress.songs[song.key] = try await spotify.find(song) ?? ""
                if n % 10 == 9 { save(progress) }
            }
            if let uri = progress.songs[song.key], !uri.isEmpty { uris.append(uri) } else { missing.append(song) }
        }
        entry.missing = missing
        progress.lists[list.id] = entry; save(progress)

        if entry.target == nil {
            say("\(list.name): 플리 만드는 중")
            var body: [String: Any] = ["name": list.name.isEmpty ? "이름 없는 플리" : list.name, "public": false]
            let note = list.note.split(whereSeparator: \.isNewline).joined(separator: " ")
            if !note.isEmpty { body["description"] = String(note.prefix(300)) }
            let made = try await spotify.call("POST", "/me/playlists", json: body, again: false)
            guard let id = made["id"] as? String else { throw Problem(text: "Spotify가 플리 주소를 주지 않았어요.") }
            entry.target = id
            progress.lists[list.id] = entry; save(progress)
        } else if entry.added < uris.count {
            // An answer may have been lost after the songs went in, so Spotify's own count decides.
            let now = try await spotify.call("GET", "/playlists/\(entry.target!)/items", query: ["limit": "1"])
            if let total = now["total"] as? Int { entry.added = min(total, uris.count) }
        }
        while entry.added < uris.count {
            say("\(list.name): 곡 넣는 중 \(entry.added)/\(uris.count)")
            let part = Array(uris[entry.added..<min(entry.added + 100, uris.count)])
            try await spotify.call("POST", "/playlists/\(entry.target!)/items", json: ["uris": part], again: false)
            entry.added += part.count
            progress.lists[list.id] = entry; save(progress)
        }
        if !entry.coverDone, let image = cover(list) {
            say("\(list.name): 커버 넣는 중")
            try await spotify.call("PUT", "/playlists/\(entry.target!)/images", jpeg: image)
            entry.coverDone = true
        }
        entry.done = true
        progress.lists[list.id] = entry; save(progress)
    }
}

// MARK: - Playlists another service has moved already

/// Gives playlists that are in Spotify already the cover of the Apple Music one of the same name, and takes
/// TuneMyMusic's advertisement out of their descriptions. Needs no search, so it is a request or two a playlist.
final class Tidy {
    struct Result { var covers = 0, notes = 0, alone: [String] = [], problems: [String] = [] }
    struct There { var id: String, name: String, note: String, count: Int }

    let spotify: Spotify
    var progress: Progress
    var save: (Progress) -> Void
    var cover: (SourcePlaylist) -> Data?
    var say: (String) -> Void = { _ in }
    /// Spotify refuses an empty description, so one that only looks empty is put in; the first it takes is kept.
    private var blanks = [" ", "\u{200B}", "\u{2800}"]

    init(spotify: Spotify, progress: Progress, save: @escaping (Progress) -> Void, cover: @escaping (SourcePlaylist) -> Data?) {
        self.spotify = spotify; self.progress = progress; self.save = save; self.cover = cover
    }

    static func advert(_ note: String) -> Bool { note.lowercased().filter { !$0.isWhitespace }.contains("tunemymusic") }
    static func key(_ name: String) -> String { name.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping.lowercased() }

    /// Each Apple Music playlist with the Spotify one of its name; of several, the ones closest in length go together.
    static func pairs(_ lists: [SourcePlaylist], _ there: [There]) -> [(SourcePlaylist, There)] {
        var result: [(SourcePlaylist, There)] = []
        let named = Dictionary(grouping: there) { key($0.name) }
        for (name, mine) in Dictionary(grouping: lists, by: { key($0.name) }) where !name.isEmpty {
            var all = mine.flatMap { l in (named[name] ?? []).map { (l, $0, abs(l.songs.count - $0.count)) } }.sorted { $0.2 < $1.2 }
            while let best = all.first {
                result.append((best.0, best.1))
                all.removeAll { $0.0.id == best.0.id || $0.1.id == best.1.id }
            }
        }
        return result.sorted { $0.0.name < $1.0.name }
    }

    func run(_ lists: [SourcePlaylist]) async throws -> Result {
        say("Spotify 플리 확인하는 중")
        let me = try await spotify.call("GET", "/me")["id"] as? String
        var there: [There] = [], offset = 0
        while true {
            let page = try await spotify.call("GET", "/me/playlists", query: ["limit": "50", "offset": "\(offset)"])
            let items = page["items"] as? [Any] ?? []
            for case let p as [String: Any] in items {
                guard let id = p["id"] as? String, let owner = (p["owner"] as? [String: Any])?["id"] as? String, owner == me else { continue }
                let songs = (p["items"] ?? p["tracks"]) as? [String: Any]
                there.append(There(id: id, name: p["name"] as? String ?? "", note: p["description"] as? String ?? "", count: songs?["total"] as? Int ?? 0))
            }
            offset += items.count
            if items.isEmpty || page["next"] as? String == nil { break }
        }

        var result = Result()
        let pairs = Self.pairs(lists, there), mine = Dictionary(uniqueKeysWithValues: pairs.map { ($0.1.id, $0.0) })
        let paired = Set(pairs.map(\.0.id))
        result.alone = lists.filter { !paired.contains($0.id) }.map(\.name)
        var covered = Set(progress.covered ?? []).union(progress.lists.values.compactMap { $0.coverDone ? $0.target : nil })

        for (n, p) in there.enumerated() {
            say("\(p.name): 정리하는 중 \(n + 1)/\(there.count)")
            do {
                if Self.advert(p.note) { try await describe(p, mine[p.id]?.note ?? ""); result.notes += 1 }
                if !covered.contains(p.id), let l = mine[p.id], let image = cover(l) {
                    try await spotify.call("PUT", "/playlists/\(p.id)/images", jpeg: image)
                    covered.insert(p.id); progress.covered = covered.sorted(); save(progress); result.covers += 1
                }
            } catch let e as Problem where !e.stopsEverything { result.problems.append("\(p.name): \(e.text)") }
        }
        return result
    }

    private func describe(_ p: There, _ original: String) async throws {
        let note = original.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        if !note.isEmpty, !Self.advert(note) {
            try await spotify.call("PUT", "/playlists/\(p.id)", json: ["description": String(note.prefix(300))]); return
        }
        while true {
            do { try await spotify.call("PUT", "/playlists/\(p.id)", json: ["description": blanks[0]]); return }
            catch let e as Problem where e.status == 400 && blanks.count > 1 { blanks.removeFirst() }
        }
    }
}
