import MediaPlayer
import MusicKit
import SwiftUI
import UIKit

enum Files {
    static let folder: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    static let covers = folder.appendingPathComponent("covers")
    static let library = folder.appendingPathComponent("library.json")
    static let progress = folder.appendingPathComponent("progress.json")

    static func read<T: Decodable>(_ type: T.Type, _ url: URL) -> T? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }
    static func write<T: Encodable>(_ value: T, _ url: URL) {
        try? JSONEncoder().encode(value).write(to: url, options: .atomic)
    }
}

/// Reads playlists, songs, folders and covers out of the Music app's library on this phone.
@MainActor
enum LibraryReader {
    static func allowed() async -> Bool {
        let media = await withCheckedContinuation { c in MPMediaLibrary.requestAuthorization { c.resume(returning: $0) } }
        _ = await MusicAuthorization.request()
        return media == .authorized
    }

    static func read(_ say: @escaping (String) -> Void) async -> [SourcePlaylist] {
        let all = (MPMediaQuery.playlists().collections ?? []).compactMap { $0 as? MPMediaPlaylist }
        func number(_ p: MPMediaPlaylist, _ key: String) -> UInt64 { (p.value(forProperty: key) as? NSNumber)?.uint64Value ?? 0 }
        let byID = Dictionary(all.map { ($0.persistentID, $0) }) { a, _ in a }
        let parents = Set(all.map { number($0, "parentPersistentID") })
        let kit = await musicKitPlaylists()
        try? FileManager.default.createDirectory(at: Files.covers, withIntermediateDirectories: true)

        var result: [SourcePlaylist] = []
        for (n, p) in all.enumerated() {
            if number(p, "isFolder") != 0 || parents.contains(p.persistentID) { continue }
            if p.playlistAttributes.contains(.smart) || p.playlistAttributes.contains(.genius) { continue }
            let name = p.name ?? ""
            say("읽는 중 \(n + 1)/\(all.count): \(name)")
            await Task.yield()
            let songs = p.items.filter { $0.mediaType.contains(.music) || $0.mediaType.contains(.musicVideo) }.map {
                Song(title: $0.title ?? "", artist: $0.artist ?? $0.albumArtist ?? "", album: $0.albumTitle ?? "", seconds: $0.playbackDuration)
            }.filter { !$0.title.isEmpty }
            if songs.isEmpty { continue }

            var path: [String] = [], up = number(p, "parentPersistentID")
            while up != 0, let f = byID[up], path.count < 10 { path.insert(f.name ?? "", at: 0); up = number(f, "parentPersistentID") }

            let id = String(p.persistentID)
            var file: String?
            if let image = await cover(p, kit), let jpeg = squareJPEG(image) {
                file = id + ".jpg"
                do { try jpeg.write(to: Files.covers.appendingPathComponent(file!), options: .atomic) } catch { file = nil }
            }
            result.append(SourcePlaylist(id: id, name: name, folder: path, note: p.descriptionText ?? "", songs: songs, coverFile: file))
        }
        return result
    }

    // MARK: covers

    private static func musicKitPlaylists() async -> [Playlist] {
        guard MusicAuthorization.currentStatus == .authorized else { return [] }
        var request = MusicLibraryRequest<Playlist>()
        request.limit = 5000
        return (try? await request.response())?.items.map { $0 } ?? []
    }

    private static func cover(_ p: MPMediaPlaylist, _ kit: [Playlist]) async -> UIImage? {
        if let image = await systemArtwork(p) { return image }
        let ids = [String(p.persistentID), String(Int64(bitPattern: p.persistentID))]
        let named = kit.filter { $0.name == p.name }
        guard let match = kit.first(where: { ids.contains($0.id.rawValue) }) ?? (named.count == 1 ? named[0] : nil),
              let art = match.artwork else { return nil }
        if let url = art.url(width: 1000, height: 1000), let image = await load(url) { return image }
        return await drawn(art)
    }

    /// The Music app's own picture for the playlist. Not a documented call, so every step checks that it is there.
    private static func systemArtwork(_ p: MPMediaPlaylist) async -> UIImage? {
        let get = NSSelectorFromString("artworkCatalog"), ask = NSSelectorFromString("requestImageWithCompletion:")
        guard p.responds(to: get), let catalog = p.perform(get)?.takeUnretainedValue() as? NSObject, catalog.responds(to: ask) else { return nil }
        if catalog.responds(to: NSSelectorFromString("setFittingSize:")) { catalog.setValue(NSValue(cgSize: CGSize(width: 1000, height: 1000)), forKey: "fittingSize") }
        if catalog.responds(to: NSSelectorFromString("setDestinationScale:")) { catalog.setValue(1.0, forKey: "destinationScale") }
        return await once(seconds: 6) { finish in
            let block: @convention(block) (AnyObject?) -> Void = { finish($0 as? UIImage) }
            _ = catalog.perform(ask, with: unsafeBitCast(block, to: AnyObject.self))
        }
    }

    private static func load(_ url: URL) async -> UIImage? {
        var target = url
        if url.scheme?.lowercased() == "musickit" {
            let values = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.compactMap(\.value) ?? []
            guard let web = values.first(where: { $0.hasPrefix("https://") }).flatMap({
                URL(string: $0.replacingOccurrences(of: "{w}x{h}", with: "1000x1000").replacingOccurrences(of: "{c}", with: "cc").replacingOccurrences(of: "{f}", with: "jpg"))
            }) else { return nil }
            target = web
        }
        guard target.scheme == "https", let (data, response) = try? await URLSession.shared.data(from: target),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return UIImage(data: data)
    }

    /// Lets MusicKit draw the cover behind the screen and takes a picture of it.
    private static func drawn(_ art: Artwork) async -> UIImage? {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else { return nil }
        let side: CGFloat = 320
        let host = UIHostingController(rootView: ArtworkImage(art, width: side, height: side).ignoresSafeArea())
        host.view.frame = CGRect(x: 0, y: 0, width: side, height: side)
        window.insertSubview(host.view, at: 0)
        defer { host.view.removeFromSuperview() }
        for _ in 0..<12 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true) }
            if !flat(image) { return image }
        }
        return nil
    }

    private static func once(seconds: Double, _ start: (@escaping (UIImage?) -> Void) -> Void) async -> UIImage? {
        await withCheckedContinuation { c in
            let lock = NSLock(); var open = true
            let finish: (UIImage?) -> Void = { image in
                lock.lock(); let mine = open; open = false; lock.unlock()
                if mine { c.resume(returning: image) }
            }
            start(finish)
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { finish(nil) }
        }
    }

    /// One colour all over means the picture has not been drawn yet.
    static func flat(_ image: UIImage) -> Bool {
        var px = [UInt8](repeating: 0, count: 16 * 16 * 4)
        guard let cg = image.cgImage, let c = CGContext(data: &px, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return true }
        c.draw(cg, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        return (0..<3).allSatisfy { ch in
            let v = stride(from: ch, to: px.count, by: 4).map { Int(px[$0]) }
            return v.max()! - v.min()! < 6
        }
    }

    /// Spotify takes at most 256 KB after Base64.
    static func squareJPEG(_ image: UIImage) -> Data? {
        let w = image.size.width, h = image.size.height
        guard w > 0, h > 0 else { return nil }
        for side in [CGFloat(640), 480, 300] {
            let k = side / min(w, h), format = UIGraphicsImageRendererFormat()
            format.scale = 1; format.opaque = true
            let square = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
                image.draw(in: CGRect(x: (side - w * k) / 2, y: (side - h * k) / 2, width: w * k, height: h * k))
            }
            for q in [0.92, 0.85, 0.75, 0.6, 0.45] {
                if let d = square.jpegData(compressionQuality: q), (d.count + 2) / 3 * 4 <= 255 * 1024 { return d }
            }
        }
        return nil
    }
}
