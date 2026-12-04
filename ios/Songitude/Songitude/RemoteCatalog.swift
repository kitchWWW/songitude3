import Foundation
import CoreLocation

/// One published walk as listed in walks/manifest.json.
struct RemoteWalk: Identifiable, Codable {
    let id: String
    let name: String
    let creator: String?
    let about: String?
    let center: [Double]?
    let zoom: Double?
    let shapeCount: Int?
    let sizeBytes: Int?
    let artistId: String?   // absent on walks published before artist pages existed
    let artUrl: String?     // album art, when the bundle shipped one
    let updatedAt: String?  // revision stamp; a cached copy older than this is stale
    let portable: Bool?     // carries a startAnchor ⇒ "listen from anywhere"
    let base: String        // https://…/walks/<id>
    let mapUrl: String      // https://…/walks/<id>/map.json

    var centerCoord: CLLocationCoordinate2D? {
        guard let c = center, c.count == 2 else { return nil }
        return CLLocationCoordinate2D(latitude: c[0], longitude: c[1])
    }
    var creatorText: String { (creator?.isEmpty == false) ? creator! : "" }
}

struct WalkManifest: Codable { let version: Int; let walks: [RemoteWalk] }

/// An artist's public page, written by the editor and served from artists/<id>.json.
struct ArtistProfile: Codable {
    let id: String
    let name: String?
    let bio: String?          // markdown source
    let bgColor: String?      // "#rrggbb"

    var displayName: String { (name?.isEmpty == false) ? name! : "Unknown artist" }
}

/// Fetches artist profiles on demand and keeps them in memory for the session. Profiles are tiny
/// and live outside the manifest, so an edited bio shows up without republishing any walk.
/// Main-queue confined, like RemoteCatalog: `load` is called from views and publishes back on main.
final class ArtistStore: ObservableObject {
    @Published private(set) var profiles: [String: ArtistProfile] = [:]
    @Published private(set) var failed: Set<String> = []
    private var inFlight: Set<String> = []

    static func url(for id: String) -> URL? {
        URL(string: "https://songitude-walks.s3.amazonaws.com/artists/\(id).json")
    }

    func profile(_ id: String) -> ArtistProfile? { profiles[id] }

    func load(_ id: String) {
        guard profiles[id] == nil, !inFlight.contains(id), let url = Self.url(for: id) else { return }
        inFlight.insert(id)
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            let decoded = data.flatMap { try? JSONDecoder().decode(ArtistProfile.self, from: $0) }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.inFlight.remove(id)
                if let p = decoded { self.profiles[id] = p } else { self.failed.insert(id) }
            }
        }.resume()
    }
}

/// Fetches the public catalog and keeps it sorted nearest-first using the last-known location
/// (never requests a new fix).
final class RemoteCatalog: ObservableObject {
    @Published private(set) var walks: [RemoteWalk] = []
    @Published private(set) var loading = false
    @Published var error: String?

    static let manifestURL = URL(string: "https://songitude-walks.s3.amazonaws.com/walks/manifest.json")!

    /// `completion` fires on the main queue once the catalog has settled (success or failure), so
    /// pull-to-refresh can hold its spinner for the real duration of the fetch.
    func refresh(near: CLLocationCoordinate2D?, completion: (() -> Void)? = nil) {
        loading = true
        var req = URLRequest(url: Self.manifestURL)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { [weak self] data, _, err in
            DispatchQueue.main.async {
                defer { completion?() }
                guard let self = self else { return }
                self.loading = false
                guard let data = data, let m = try? JSONDecoder().decode(WalkManifest.self, from: data) else {
                    self.error = err?.localizedDescription ?? "Couldn't load the catalog."
                    return
                }
                self.error = nil
                self.walks = Self.sorted(m.walks, near: near)
            }
        }.resume()
    }

    /// Re-sort the current list against a (possibly newly-available) location.
    func resort(near: CLLocationCoordinate2D?) { walks = Self.sorted(walks, near: near) }

    private static func sorted(_ walks: [RemoteWalk], near: CLLocationCoordinate2D?) -> [RemoteWalk] {
        guard let here = near else {
            return walks.sorted { ($0.name).localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        let me = CLLocation(latitude: here.latitude, longitude: here.longitude)
        return walks.sorted { a, b in
            let da = a.centerCoord.map { me.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude)) } ?? .greatestFiniteMagnitude
            let db = b.centerCoord.map { me.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude)) } ?? .greatestFiniteMagnitude
            return da < db
        }
    }
}

// MARK: - Search

/// The walk list's search box, by words. Ported rule for rule to Android's `WalkSearch`
/// (data/WalkSearch.kt): the same query has to find the same walks on either phone.
enum WalkSearch {
    /// Case- and accent-insensitive, so "cafe" finds "Café".
    static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// Every word of the query has to begin a word somewhere in the walk: its name, creator, artist
    /// name or description. A walk whose name holds every word comes first, then one found through
    /// its artist, then through its description, each group in the list's own nearest-first order.
    ///
    /// In a description a word of one or two letters has to be the whole word. Names are typed
    /// ahead ("la" → Lament), but prose starts a word with almost any two letters: "LA" found
    /// three walks through "landscape" and "late". "DC" and "NYC" still find the walks that say so.
    static func textMatches(_ query: String, in walks: [RemoteWalk],
                            artistName: (RemoteWalk) -> String?) -> [RemoteWalk] {
        let words = fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        var ranked: [(rank: Int, order: Int, walk: RemoteWalk)] = []
        for (i, w) in walks.enumerated() {
            let name = fold(w.name)
            let people = fold(w.creatorText + "\n" + (artistName(w) ?? ""))
            let about = fold(w.about ?? "")
            func inName(_ q: String) -> Bool { find(q, in: name) }
            func inPeople(_ q: String) -> Bool { inName(q) || find(q, in: people) }
            func anywhere(_ q: String) -> Bool { inPeople(q) || find(q, in: about, whole: q.count < 3) }
            if words.allSatisfy(inName) { ranked.append((0, i, w)) }
            else if words.allSatisfy(inPeople) { ranked.append((1, i, w)) }
            else if words.allSatisfy(anywhere) { ranked.append((2, i, w)) }
        }
        return ranked.sorted { ($0.rank, $0.order) < ($1.rank, $1.order) }.map(\.walk)
    }

    /// Whether `word` starts a word in `hay` — or, with `whole`, is one. Anywhere-in-a-word made
    /// two letters useless: "la" found six of nine walks through "place" and "play".
    private static func find(_ word: String, in hay: String, whole: Bool = false) -> Bool {
        func isWordChar(_ c: Character) -> Bool { c.isLetter || c.isNumber }
        var from = hay.startIndex
        while let r = hay.range(of: word, range: from..<hay.endIndex) {
            let startsWord = r.lowerBound == hay.startIndex || !isWordChar(hay[hay.index(before: r.lowerBound)])
            let endsWord = r.upperBound == hay.endIndex || !isWordChar(hay[r.upperBound])
            if startsWord && (!whole || endsWord) { return true }
            from = hay.index(after: r.lowerBound)
        }
        return false
    }
}

/// A place the search text named, as the system geocoder understood it.
struct SearchPlace {
    /// How the place is matched against walks. A city has a centre and a size, so walks are found
    /// by distance. A state or a country has neither: Apple puts "Texas" at Austin and "California"
    /// at Sacramento, and "DC" comes back with no city at all, so no radius would be right for all
    /// three. Those are matched by asking which state and country each walk is in instead.
    enum Scope { case local, region, country }

    let label: String
    let scope: Scope
    let coordinate: CLLocationCoordinate2D
    let region: String?    // administrative area, as this geocoder spells it ("TX")
    let country: String?   // ISO code

    /// The search section's heading: "Near New York", "In Texas".
    var heading: String { (scope == .local ? "Near " : "In ") + label }
}

/// The walk list's search box, by place: "NYC", "Brooklyn", "Texas", a zip code. Ported rule for
/// rule to Android's `PlaceSearch`; Apple's geocoder and Google's may still place a name a little
/// differently (see android/PARITY.md).
///
/// Only the typed text goes to the geocoder — never the listener's location, which stays on the
/// phone as the privacy policy promises. Reverse lookups send a walk's published centre, which is
/// public already.
@MainActor
enum PlaceSearch {
    /// How far from a city-sized place a walk can be and still be "near" it. Apple sizes New York
    /// at about 34 km across its centre, so this takes in all five boroughs.
    static let localRadius: CLLocationDistance = 40_000

    /// Each walk's state and country, looked up once per launch and only when a search names a
    /// state or a country. Keyed by id and centre, so a walk republished somewhere else is redone.
    private static var walkAreas: [String: (region: String?, country: String?)] = [:]

    /// The place the text names, or nil when it names none or only a street. Words that are walk
    /// names often resolve to a street somewhere ("shimmers" is Stammers Ln, NY), and a walk shown
    /// as "near" a stranger's lane would be nonsense, so street-level answers are dropped.
    static func lookUp(_ query: String) async -> SearchPlace? {
        guard let p = try? await CLGeocoder().geocodeAddressString(query).first,
              let loc = p.location, isBlank(p.thoroughfare) else { return nil }
        let scope: SearchPlace.Scope
        if !isBlank(p.locality) || !isBlank(p.subLocality) || !isBlank(p.postalCode) { scope = .local }
        else if !isBlank(p.administrativeArea) { scope = .region }
        else if !isBlank(p.isoCountryCode) { scope = .country }
        else { return nil }
        let label = [p.name, p.locality, p.administrativeArea, p.country]
            .compactMap { $0 }.first { !$0.isEmpty } ?? query
        return SearchPlace(label: label, scope: scope, coordinate: loc.coordinate,
                           region: p.administrativeArea, country: p.isoCountryCode)
    }

    /// The walks at `place`: nearest-first around a city, in list order across a state or country.
    static func walks(at place: SearchPlace, in walks: [RemoteWalk]) async -> [RemoteWalk] {
        switch place.scope {
        case .local:
            let there = CLLocation(latitude: place.coordinate.latitude, longitude: place.coordinate.longitude)
            return walks.compactMap { w -> (RemoteWalk, CLLocationDistance)? in
                guard let c = w.centerCoord else { return nil }
                let d = there.distance(from: CLLocation(latitude: c.latitude, longitude: c.longitude))
                return d <= localRadius ? (w, d) : nil
            }
            .sorted { $0.1 < $1.1 }.map(\.0)
        case .region, .country:
            var found: [RemoteWalk] = []
            for w in walks {
                guard let area = await area(of: w), !Task.isCancelled else { continue }
                let sameCountry = area.country != nil && area.country == place.country
                let match = place.scope == .country ? sameCountry : sameCountry && area.region == place.region
                if match { found.append(w) }
            }
            return found
        }
    }

    private static func area(of w: RemoteWalk) async -> (region: String?, country: String?)? {
        guard let c = w.centerCoord else { return nil }
        let key = "\(w.id)@\(c.latitude),\(c.longitude)"
        if let known = walkAreas[key] { return known }
        guard let p = try? await CLGeocoder()
            .reverseGeocodeLocation(CLLocation(latitude: c.latitude, longitude: c.longitude)).first
        else { return nil }
        let area = (region: p.administrativeArea, country: p.isoCountryCode)
        walkAreas[key] = area
        return area
    }

    private static func isBlank(_ s: String?) -> Bool { s?.isEmpty ?? true }
}

/// Downloads a published walk's files into a local cache directory and returns a local Experience
/// (identical in shape to a bundled one, so the audio engine needs no changes).
enum WalkDownloader {
    static func cacheDir(for id: String) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("walks/\(id)", isDirectory: true)
    }
    static func isDownloaded(_ id: String) -> Bool {
        // A ".complete" marker is written only after every file has downloaded.
        FileManager.default.fileExists(atPath: cacheDir(for: id).appendingPathComponent(".complete").path)
    }
    private static func versionURL(_ id: String) -> URL {
        cacheDir(for: id).appendingPathComponent(".version")
    }
    private static func cachedVersion(_ id: String) -> String? {
        try? String(contentsOf: versionURL(id), encoding: .utf8)
    }

    /// A cached walk is only safe to open as-is when it matches the catalog's current revision.
    /// Republishing keeps the walk's id, so without this check an edited title, description or
    /// intro colour would never reach a device that had already downloaded the walk.
    static func isUpToDate(_ walk: RemoteWalk) -> Bool {
        isDownloaded(walk.id) && cachedVersion(walk.id) == (walk.updatedAt ?? "")
    }

    /// Deleting a walk also forgets that its intro was heard. Re-downloading is a fresh start, and
    /// a listener who deliberately removed and re-added a walk expects it to open the way it did
    /// the first time — the one-hour gate only exists to survive a resume, not a reinstall.
    static func deleteCache(_ id: String) {
        try? FileManager.default.removeItem(at: cacheDir(for: id))
        UserDefaults.standard.removeObject(forKey: RenderEngine.introGateKey(id))
    }
    /// Every walk currently complete on disk.
    static func downloadedIds() -> Set<String> {
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("walks", isDirectory: true)
        let entries = (try? FileManager.default.contentsOfDirectory(at: root,
                                                                    includingPropertiesForKeys: nil,
                                                                    options: [.skipsHiddenFiles])) ?? []
        return Set(entries.map(\.lastPathComponent).filter(isDownloaded))
    }

    /// Drop every downloaded walk (used by Settings → Advanced → Reset app), and every intro gate
    /// with them, for the same reason deleteCache clears one.
    /// The first launch of every new build starts with no downloaded walks and an empty URLCache.
    /// Installing over an older build keeps both, and an older build could have cached a walk
    /// file that has since been fixed on the server (see `fetch`). A fresh install counts too: the
    /// stored build is simply absent. Rebuilding the same build number in Xcode doesn't trigger it.
    static func clearCachesIfNewBuild() {
        let key = "cachesClearedForBuild"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        guard UserDefaults.standard.string(forKey: key) != build else { return }
        deleteAllCaches()
        UserDefaults.standard.set(build, forKey: key)
    }

    static func deleteAllCaches() {
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("walks", isDirectory: true)
        try? FileManager.default.removeItem(at: root)
        URLCache.shared.removeAllCachedResponses()   // responses cached before fetch() opted out
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix(RenderEngine.introGateKeyPrefix) {
            defaults.removeObject(forKey: key)
        }
    }

    /// Loads an already-downloaded walk from cache (nil if not fully present).
    static func cachedExperience(_ id: String) -> Experience? {
        let dir = cacheDir(for: id)
        guard isDownloaded(id),
              let data = try? Data(contentsOf: dir.appendingPathComponent("map.json")),
              let map = try? JSONDecoder().decode(SoundMap.self, from: data) else { return nil }
        return Experience(id: id, directory: dir, map: map)
    }

    /// Download map.json + all referenced audio + album art. progress in 0...1 on the main queue.
    /// `mapReady` fires as soon as map.json is parsed — long before the audio arrives — so the UI
    /// can show the right walk immediately instead of sitting on the previous one.
    static func download(_ walk: RemoteWalk,
                         mapReady: @escaping (SoundMap) -> Void = { _ in },
                         progress: @escaping (Double) -> Void,
                         completion: @escaping (Result<Experience, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let dir = cacheDir(for: walk.id)
                try FileManager.default.createDirectory(at: dir.appendingPathComponent("audio"),
                                                        withIntermediateDirectories: true)
                let mapData = try fetch(walk.mapUrl)
                try mapData.write(to: dir.appendingPathComponent("map.json"))
                let map = try JSONDecoder().decode(SoundMap.self, from: mapData)
                DispatchQueue.main.async { mapReady(map) }

                var rels = Set(map.shapes.compactMap { $0.audioFile }.map { "audio/\($0)" })
                if let art = map.albumArt, !art.isEmpty { rels.insert(art) }
                if let intro = map.intro, !intro.isEmpty { rels.insert("audio/\(intro)") }
                if let exit = map.exit, !exit.isEmpty { rels.insert("audio/\(exit)") }
                // Label artwork, or an image label would quietly fall back to its text on device.
                for l in map.labels ?? [] {
                    if let img = l.image, !img.isEmpty { rels.insert("images/\(img)") }
                }
                let list = Array(rels)
                for (i, rel) in list.enumerated() {
                    let dest = dir.appendingPathComponent(rel)
                    // A clip already on disk is reused (a new clip means a new name). Everything
                    // else is fetched again, since an edited cover or label image keeps its name.
                    let isAudio = rel.hasPrefix("audio/")
                    if !isAudio || !FileManager.default.fileExists(atPath: dest.path) {
                        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(),
                                                                withIntermediateDirectories: true)
                        let enc = rel.split(separator: "/").map {
                            $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0)
                        }.joined(separator: "/")
                        let data = try fetch(walk.base + "/" + enc, cached: isAudio)
                        try data.write(to: dest)
                    }
                    let done = Double(i + 1) / Double(max(1, list.count))
                    DispatchQueue.main.async { progress(done) }
                }
                try? Data().write(to: dir.appendingPathComponent(".complete"))   // mark fully downloaded
                try? (walk.updatedAt ?? "").write(to: versionURL(walk.id), atomically: true, encoding: .utf8)
                let exp = Experience(id: walk.id, directory: dir, map: map)
                DispatchQueue.main.async { completion(.success(exp)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    /// Synchronous download-to-memory (called on a background queue). Streams via URLSession to
    /// avoid holding the whole response before we get it; fine for audio-sized files.
    ///
    /// `cached: false` skips URLCache. S3 sends no Cache-Control, so URLSession guesses a freshness
    /// window from Last-Modified, and a walk republished in place (same URLs) came back as the old
    /// map.json even though `updatedAt` had already said to re-download. Only audio may be cached:
    /// replacing a clip in the editor gives it a new file name, so a stale copy is never asked for.
    /// map.json, album art and label images keep their names when edited, so they always go to S3.
    private static func fetch(_ urlString: String, cached: Bool = false) throws -> Data {
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }
        var result: Data?
        var thrown: Error?
        let sem = DispatchSemaphore(value: 0)
        var req = URLRequest(url: url)
        if !cached { req.cachePolicy = .reloadIgnoringLocalCacheData }
        URLSession.shared.dataTask(with: req) { data, resp, err in
            if let err = err { thrown = err }
            else if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                thrown = URLError(.init(rawValue: URLError.badServerResponse.rawValue))
            } else { result = data }
            sem.signal()
        }.resume()
        sem.wait()
        if let thrown = thrown { throw thrown }
        guard let data = result else { throw URLError(.cannotParseResponse) }
        return data
    }
}
