import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "ok   " : "FAIL ", what); if !ok { failures += 1 } }

final class Fake: Transport {
    var log: [(String, String, Data?)] = []
    var handler: (URLRequest, Int) throws -> (Int, [String: String], Any) = { _, _ in (200, [:], [:]) }
    func send(_ r: URLRequest) async throws -> (Data, HTTPURLResponse) {
        log.append((r.httpMethod!, r.url!.path, r.httpBody))
        let (status, headers, body) = try handler(r, log.count)
        return (try JSONSerialization.data(withJSONObject: body), HTTPURLResponse(url: r.url!, statusCode: status, httpVersion: nil, headerFields: headers)!)
    }
    func count(_ m: String, _ p: String) -> Int { log.filter { $0.0 == m && $0.1.hasSuffix(p) }.count }
}
func track(_ n: String, _ a: [String], _ s: Double, _ id: String) -> [String: Any] {
    ["uri": "spotify:track:" + id, "name": n, "artists": a.map { ["name": $0] }, "duration_ms": s * 1000]
}
func song(_ t: String, _ a: String, _ s: Double) -> Song { Song(title: t, artist: a, album: "", seconds: s) }
func c(_ t: String, _ a: String, _ s: Double) -> Candidate { Candidate(uri: "u", title: t, artists: a.components(separatedBy: ";"), seconds: s) }
func same(_ s: Song, _ x: Candidate) -> Bool { Match.score(s, x, rank: 0) > 0 }

check(same(song("밤편지", "아이유", 253), c("Through the Night", "IU", 253)) == false, "both in another script is not guessed")
check(same(song("밤편지", "아이유", 253), c("밤편지", "IU", 253.6)), "아이유 = IU when title and length agree")
check(!same(song("밤편지", "아이유", 253), c("밤편지", "Piano Cafe", 240)), "another artist's version is refused")
check(same(song("Dynamite", "방탄소년단", 199), c("Dynamite", "BTS", 199)), "방탄소년단 = BTS")
check(same(song("Blinding Lights", "The Weeknd", 200), c("Blinding Lights", "The Weeknd", 200)), "plain match")
check(!same(song("Blinding Lights", "The Weeknd", 200), c("Blinding Lights (Remix)", "The Weeknd;ROSALÍA", 205)), "remix refused")
check(!same(song("Creep", "Radiohead", 238), c("Creep - Live", "Radiohead", 240)), "live refused")
check(same(song("Creep (Live)", "Radiohead", 238), c("Creep - Live", "Radiohead", 240)), "live to live")
check(same(song("Here Comes the Sun", "The Beatles", 185), c("Here Comes The Sun - Remastered 2009", "The Beatles", 185)), "remaster ending")
check(same(song("LOVE DIVE (feat. X)", "IVE (아이브)", 177), c("LOVE DIVE", "IVE", 177)), "feat and bracketed artist")
check(same(song("봄날", "방탄소년단", 274), c("Spring Day", "BTS", 274)) == false, "translated title and artist not guessed")
check(same(song("Déjà Vu", "Beyoncé", 240), c("Deja Vu", "Beyonce", 240)), "accents")
check(!same(song("Hello", "Adele", 295), c("Hello", "Lionel Richie", 250)), "same title, other artist")
check(!same(song("Hello", "Adele", 295), c("Hello", "Lionel Richie", 295)), "same title and length, other artist")
check(!same(song("Stay", "X", 100), c("Stay", "Xavier", 100)), "short artist is not a substring match")
check(Match.queries(song("A (feat. B)", "C & D", 1)) == ["A (feat. B) C & D", "A c", "A"], "queries \(Match.queries(song("A (feat. B)", "C & D", 1)))")
check(Match.base("(G)I-DLE") == "I-DLE", "base keeps text: \(Match.base("(G)I-DLE"))")
check(Spotify.form(["q": "a&b +한"]) == "q=a%26b%20%2B%ED%95%9C", "query escaping")

let good = Token(access: "A", refresh: "R", until: Date().addingTimeInterval(3000))
let songs = (0..<150).map { song("Song number \($0)", "Band", 200) } + [song("Nowhere", "Nobody", 100)]
let lists = [SourcePlaylist(id: "1", name: "하나", folder: ["운동"], note: "줄\n바꿈", songs: songs, coverFile: "x"),
             SourcePlaylist(id: "2", name: "둘", folder: [], note: "", songs: Array(songs.prefix(3)), coverFile: nil)]
func searchAnswer(_ r: URLRequest) -> Any {
    let q = URLComponents(url: r.url!, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "q" }!.value!
    let n = q.split(separator: " ").compactMap { Int($0) }.first
    return ["tracks": ["items": n == nil ? [NSNull()] : [track("Song number \(n!)", ["Band"], 200, "t\(n!)")]]]
}

// Full run with a 429, an expired token and a dropped connection on the first add.
do {
    let net = Fake(); var made = 0, inList = 0, dropped = false, limited = false, waits: [Double] = [], order: [String] = []
    net.handler = { r, _ in
        let p = r.url!.path
        if p == "/api/token" { return (200, [:], ["access_token": "B", "expires_in": 3600]) }
        if r.value(forHTTPHeaderField: "Authorization") == "Bearer A" { return (401, [:], [:]) }
        if p.hasSuffix("/search") { if !limited { limited = true; return (429, ["Retry-After": "3"], [:]) }; return (200, [:], searchAnswer(r)) }
        if p.hasSuffix("/me/playlists") { made += 1; let j = try! JSONSerialization.jsonObject(with: r.httpBody!) as! [String: Any]; order.append(j["name"] as! String); return (201, [:], ["id": "P\(made)"]) }
        if p == "/v1/playlists/P2/items", r.httpMethod == "POST" {
            inList += ((try! JSONSerialization.jsonObject(with: r.httpBody!) as! [String: Any])["uris"] as! [Any]).count
            if !dropped { dropped = true; throw URLError(.networkConnectionLost) }
        }
        if p == "/v1/playlists/P2/items", r.httpMethod == "GET" { return (200, [:], ["total": inList]) }
        return (200, [:], [:])
    }
    let s = Spotify(clientID: "id", token: good, net: net); s.sleep = { waits.append($0) }
    var saved = Progress()
    let cover: (SourcePlaylist) -> Data? = { $0.coverFile == nil ? nil : Data([0xff, 0xd8, 1]) }
    var m = Mover(spotify: s, progress: saved, save: { saved = $0 }, cover: cover)
    var stopped = false
    do { try await m.run(lists) } catch { stopped = true; print("     stopped:", error.localizedDescription) }
    check(stopped && saved.lists["1"]?.problem != nil && saved.lists["2"]?.done == true, "stops on lost connection, first list kept")
    let searches = net.count("GET", "/search")
    m = Mover(spotify: s, progress: try JSONDecoder().decode(Progress.self, from: JSONEncoder().encode(saved)), save: { saved = $0 }, cover: cover)
    try await m.run(lists)
    check(inList == 150, "no song added twice: \(inList)")
    check(net.count("GET", "/search") == searches, "resuming does not search again")
    check(made == 2 && order == ["둘", "하나"], "one playlist each, reversed")
    check(saved.lists["1"]?.missing == [songs[150]] && saved.lists["1"]?.done == true && saved.lists["1"]?.problem == nil, "missing song reported")
    check(net.log.last { $0.0 == "PUT" }?.2 == Data([0xff, 0xd8, 1]).base64EncodedData() && net.count("PUT", "/images") == 1, "cover sent as base64 once")
    check(waits.contains(3.5) && s.token.access == "B" && s.token.refresh == "R", "waits for 429, refreshes token")
    let before = net.log.count; try await m.run(lists); check(net.log.count == before, "a finished run does nothing")
}
// Cover refused: the songs stay and only the cover is tried again.
do {
    let net = Fake(); var refuse = true
    net.handler = { r, _ in
        let p = r.url!.path
        if p.hasSuffix("/search") { return (200, [:], searchAnswer(r)) }
        if p.hasSuffix("/images"), refuse { return (403, [:], ["error": ["status": 403, "message": "Forbidden"]]) }
        return (200, [:], ["id": "P", "total": 3])
    }
    let one = SourcePlaylist(id: "9", name: "", folder: [], note: "", songs: Array(songs.prefix(3)), coverFile: "x")
    let s = Spotify(clientID: "id", token: good, net: net)
    let m = Mover(spotify: s, progress: Progress(), save: { _ in }, cover: { _ in Data([1]) })
    try await m.run([one])
    check(m.progress.lists["9"]?.done == false && m.progress.lists["9"]?.problem?.contains("403") == true, "refused cover is shown")
    refuse = false; try await m.run([one])
    check(m.progress.lists["9"]?.done == true && net.count("POST", "/items") == 1 && net.count("POST", "/me/playlists") == 1, "retry sends only the cover")
}
// A very long block stops the run.
do {
    let net = Fake(); net.handler = { _, _ in (429, ["Retry-After": "7200"], [:]) }
    let m = Mover(spotify: Spotify(clientID: "id", token: good, net: net), progress: Progress(), save: { _ in }, cover: { _ in nil })
    var text = ""; do { try await m.run(lists) } catch { text = error.localizedDescription }
    check(text.contains("120분") && net.log.count == 1, "long 429 stops: \(text)")
}
print(failures == 0 ? "ALL OK" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
