import Foundation

struct LyricWord: Equatable {
    let startTime: Double
    let endTime: Double
    let text: String
    let trailingSpace: Bool
}

struct LyricLine: Equatable {
    let time: Double
    let endTime: Double?
    let text: String
    let words: [LyricWord]

    var isWordSynced: Bool { !words.isEmpty }
}

struct SyncedLyrics {
    let lines: [LyricLine]
    let instrumental: Bool
    let isWordSynced: Bool
    let hasUsableLines: Bool

    init(lines: [LyricLine], instrumental: Bool, isWordSynced: Bool) {
        self.lines = lines
        self.instrumental = instrumental
        self.isWordSynced = isWordSynced
        self.hasUsableLines = !instrumental && lines.contains(where: { !$0.text.isEmpty })
    }

    /// Binary-searches the active lyric line for a given playback position.
    /// Word-synced TTML uses a tighter lookahead (+0.05s) for crisp vocal lock;
    /// line-synced LRC uses +0.15s.
    func activeLine(at seconds: Double, lookahead: Double? = nil) -> (index: Int, line: LyricLine)? {
        guard !lines.isEmpty else { return nil }
        let lead = lookahead ?? (isWordSynced ? 0.05 : 0.15)
        let t = seconds + lead
        guard t >= lines[0].time else { return nil }

        var lo = 0
        var hi = lines.count - 1
        var best = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            if lines[mid].time <= t {
                best = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return (best, lines[best])
    }
}

/// Zero-auth multi-tier synced lyrics fetcher:
/// 1. Better Lyrics public word-synced TTML cache (`lyrics-api.boidu.dev`)
/// 2. Unison community word-synced TTML (`unison.boidu.dev`) + LRCLIB line-synced fallback (`lrclib.net`)
/// Caches hits & misses in memory and coalesces concurrent requests per track.
final class LyricsProvider {
    static let shared = LyricsProvider()

    private enum CacheEntry {
        case hit(SyncedLyrics)
        case miss
    }

    private struct BetterLyricsResponse: Decodable {
        let ttml: String?
        let lyrics: String?
    }

    private struct LRCLibRecord: Decodable {
        let trackName: String?
        let artistName: String?
        let albumName: String?
        let duration: Double?
        let instrumental: Bool?
        let syncedLyrics: String?
    }

    private let queue = DispatchQueue(label: "com.mebin.touchbarcockpit.lyrics", qos: .utility)
    private let maxCacheEntries = 64
    private var cache: [String: CacheEntry] = [:]
    private var cacheOrder: [String] = []
    private var inFlight: [String: [(SyncedLyrics?) -> Void]] = [:]

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4.5
        cfg.timeoutIntervalForResource = 8.0
        cfg.httpAdditionalHeaders = [
            "User-Agent": "TouchBarCockpit/1.0 (https://github.com/mebinthattil/touchbar-cockpit)",
            "Accept": "application/json"
        ]
        return URLSession(configuration: cfg)
    }()

    private init() {}

    static func trackKey(title: String, artist: String) -> String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let a = artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(a)|\(t)"
    }

    /// Fetches word-synced TTML (when available) or line-synced LRC lyrics.
    /// Completion is always called on DispatchQueue.main.
    func fetchLyrics(
        title: String,
        artist: String,
        album: String,
        duration: Double,
        completion: @escaping (SyncedLyrics?) -> Void
    ) {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty, !cleanArtist.isEmpty else {
            DispatchQueue.main.async { completion(nil) }
            return
        }

        let key = Self.trackKey(title: cleanTitle, artist: cleanArtist)
        queue.async { [weak self] in
            guard let self = self else { return }

            if let cached = self.cache[key] {
                let result: SyncedLyrics?
                switch cached {
                case .hit(let lyrics): result = lyrics
                case .miss: result = nil
                }
                DispatchQueue.main.async { completion(result) }
                return
            }

            if self.inFlight[key] != nil {
                self.inFlight[key]?.append(completion)
                return
            }
            self.inFlight[key] = [completion]

            let cleanAlbum = album.trimmingCharacters(in: .whitespacesAndNewlines)
            self.fetchWordSyncedTTML(
                baseURL: "https://lyrics-api.boidu.dev/getLyrics",
                title: cleanTitle,
                artist: cleanArtist,
                album: cleanAlbum,
                duration: duration
            ) { [weak self] primaryTTML in
                guard let self = self else { return }
                if let ttml = primaryTTML, ttml.isWordSynced {
                    self.finish(key: key, result: ttml)
                    return
                }

                // Tier 2 + Tier 3 in parallel: Unison community TTML (word-synced) + LRCLIB (line-synced fallback)
                let strippedTitle = Self.cleanTrackTitle(cleanTitle)
                let primaryArtist = Self.primaryArtistName(cleanArtist)

                let group = DispatchGroup()
                var unisonResult: SyncedLyrics? = nil
                var lrclibResult: SyncedLyrics? = nil

                group.enter()
                self.fetchWordSyncedTTML(
                    baseURL: "https://unison.boidu.dev/getLyrics",
                    title: strippedTitle,
                    artist: primaryArtist,
                    album: cleanAlbum,
                    duration: duration
                ) { res in
                    unisonResult = res
                    group.leave()
                }

                // If primary missed due to remaster/feat suffix, also check boidu cache with cleaned title
                var cleanedBoiduResult: SyncedLyrics? = nil
                if strippedTitle.lowercased() != cleanTitle.lowercased() || primaryArtist.lowercased() != cleanArtist.lowercased() {
                    group.enter()
                    self.fetchWordSyncedTTML(
                        baseURL: "https://lyrics-api.boidu.dev/getLyrics",
                        title: strippedTitle,
                        artist: primaryArtist,
                        album: "",
                        duration: duration
                    ) { res in
                        cleanedBoiduResult = res
                        group.leave()
                    }
                }

                group.enter()
                self.fetchLRCLIB(
                    title: cleanTitle,
                    artist: cleanArtist,
                    album: cleanAlbum,
                    duration: duration
                ) { res in
                    lrclibResult = res
                    group.leave()
                }

                group.notify(queue: self.queue) { [weak self] in
                    guard let self = self else { return }
                    // Priority: word-synced TTML > line-synced TTML > LRCLIB line-synced
                    let chosen: SyncedLyrics?
                    if let cb = cleanedBoiduResult, cb.isWordSynced {
                        chosen = cb
                    } else if let u = unisonResult, u.isWordSynced {
                        chosen = u
                    } else if let p = primaryTTML, p.hasUsableLines {
                        chosen = p
                    } else if let u = unisonResult, u.hasUsableLines {
                        chosen = u
                    } else {
                        chosen = lrclibResult
                    }
                    self.finish(key: key, result: chosen)
                }
            }
        }
    }

    // MARK: - Tier 1 & 2: Word-Synced TTML (Better Lyrics / Unison)
    private func fetchWordSyncedTTML(
        baseURL: String,
        title: String,
        artist: String,
        album: String,
        duration: Double,
        completion: @escaping (SyncedLyrics?) -> Void
    ) {
        var comps = URLComponents(string: baseURL)
        var items: [URLQueryItem] = [
            URLQueryItem(name: "s", value: title),
            URLQueryItem(name: "a", value: artist)
        ]
        if duration > 0 {
            items.append(URLQueryItem(name: "d", value: String(Int(round(duration)))))
        }
        if !album.isEmpty {
            items.append(URLQueryItem(name: "al", value: album))
        }
        comps?.queryItems = items

        guard let url = comps?.url else {
            completion(nil)
            return
        }

        session.dataTask(with: url) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard error == nil, status == 200, let data = data,
                  let payload = try? Self.jsonDecoder.decode(BetterLyricsResponse.self, from: data),
                  let rawTTML = payload.ttml ?? payload.lyrics,
                  !rawTTML.isEmpty else {
                completion(nil)
                return
            }

            let parsed = Self.parseTTML(rawTTML, expectedDuration: duration)
            if let parsed = parsed, parsed.hasUsableLines {
                completion(parsed)
            } else {
                completion(nil)
            }
        }.resume()
    }

    // MARK: - Tier 3: LRCLIB Line-Synced Fallback
    private func fetchLRCLIB(
        title: String,
        artist: String,
        album: String,
        duration: Double,
        completion: @escaping (SyncedLyrics?) -> Void
    ) {
        var comps = URLComponents(string: "https://lrclib.net/api/get")
        var items: [URLQueryItem] = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: artist)
        ]
        if !album.isEmpty {
            items.append(URLQueryItem(name: "album_name", value: album))
        }
        if duration > 0 {
            items.append(URLQueryItem(name: "duration", value: String(Int(round(duration)))))
        }
        comps?.queryItems = items

        guard let url = comps?.url else {
            completion(nil)
            return
        }

        session.dataTask(with: url) { [weak self] data, response, error in
            guard let self = self else { completion(nil); return }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0

            if error == nil, status == 200, let data = data,
               let rec = try? Self.jsonDecoder.decode(LRCLibRecord.self, from: data) {
                if rec.instrumental == true {
                    completion(nil)
                    return
                }
                if let raw = rec.syncedLyrics, !raw.isEmpty {
                    let parsed = Self.parseLRC(raw)
                    let synced = SyncedLyrics(lines: parsed, instrumental: false, isWordSynced: false)
                    if synced.hasUsableLines {
                        completion(synced)
                        return
                    }
                }
            }

            // Fall back to /api/search with cleaned edition suffixes
            self.fetchLRCLIBSearch(title: title, artist: artist, duration: duration, completion: completion)
        }.resume()
    }

    private func fetchLRCLIBSearch(
        title: String,
        artist: String,
        duration: Double,
        completion: @escaping (SyncedLyrics?) -> Void
    ) {
        let strippedTitle = Self.cleanTrackTitle(title)
        let primaryArtist = Self.primaryArtistName(artist)

        var comps = URLComponents(string: "https://lrclib.net/api/search")
        comps?.queryItems = [
            URLQueryItem(name: "track_name", value: strippedTitle),
            URLQueryItem(name: "artist_name", value: primaryArtist)
        ]
        guard let url = comps?.url else {
            completion(nil)
            return
        }

        session.dataTask(with: url) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard error == nil, status == 200, let data = data,
                  let records = try? Self.jsonDecoder.decode([LRCLibRecord].self, from: data),
                  !records.isEmpty else {
                completion(nil)
                return
            }

            let targetArtistLower = primaryArtist.lowercased()
            let targetTitleLower = strippedTitle.lowercased()

            var bestRecord: LRCLibRecord?
            var bestScore = Double.greatestFiniteMagnitude

            for rec in records {
                guard rec.instrumental != true,
                      let raw = rec.syncedLyrics,
                      !raw.isEmpty else {
                    continue
                }

                let durDiff: Double
                if duration > 0, let recDur = rec.duration, recDur > 0 {
                    durDiff = abs(recDur - duration)
                    if durDiff > 8.0 { continue }
                } else {
                    durDiff = 2.0
                }

                var score = durDiff
                let recArtistLower = (rec.artistName ?? "").lowercased()
                let recTitleLower = Self.cleanTrackTitle(rec.trackName ?? "").lowercased()
                if recArtistLower == targetArtistLower || recArtistLower.contains(targetArtistLower) {
                    score -= 1.5
                }
                if recTitleLower == targetTitleLower {
                    score -= 1.0
                }

                if score < bestScore {
                    bestScore = score
                    bestRecord = rec
                }
            }

            if let raw = bestRecord?.syncedLyrics {
                let parsed = Self.parseLRC(raw)
                let synced = SyncedLyrics(lines: parsed, instrumental: false, isWordSynced: false)
                if synced.hasUsableLines {
                    completion(synced)
                    return
                }
            }
            completion(nil)
        }.resume()
    }

    private func finish(key: String, result: SyncedLyrics?) {
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.cache[key] == nil {
                self.cacheOrder.append(key)
                if self.cacheOrder.count > self.maxCacheEntries {
                    let evicted = self.cacheOrder.removeFirst()
                    self.cache.removeValue(forKey: evicted)
                }
            }
            self.cache[key] = result.map { .hit($0) } ?? .miss

            let callbacks = self.inFlight.removeValue(forKey: key) ?? []
            DispatchQueue.main.async {
                for cb in callbacks {
                    cb(result)
                }
            }
        }
    }

    // Pre-compiled regexes & shared JSONDecoder (eliminates ~60 ICU regex compilations per LRCLIB search!)
    private static let jsonDecoder = JSONDecoder()
    private static let dashRegexes: [NSRegularExpression] = [
        #"\s+-\s+.*(remaster|radio edit|single version|album version|explicit|clean|bonus track|deluxe|anniversary|live|mono|stereo|feat\.|ft\.|with ).*$"#,
        #"\s+-\s+\d{4}\s+.*$"#
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    private static let bracketRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\s*[\(\[](feat\.|ft\.|with |remaster|deluxe|bonus|radio edit|single version|explicit|clean|official|live|from )[^\)\]]*[\)\]]"#,
        options: [.caseInsensitive]
    )
    private static let whitespaceRegex: NSRegularExpression? = try? NSRegularExpression(pattern: #"\s+"#, options: [])
    private static let lrcTagRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\[(\d{1,3}):(\d{2})(?:[\.:](\d{1,3}))?\]"#,
        options: []
    )

    // MARK: - Title / Artist Normalization
    private static func cleanTrackTitle(_ title: String) -> String {
        var s = title.trimmingCharacters(in: .whitespacesAndNewlines)
        for regex in dashRegexes {
            let range = NSRange(s.startIndex..<s.endIndex, in: s)
            s = regex.stringByReplacingMatches(in: s, options: [], range: range, withTemplate: "")
        }
        if let regex = bracketRegex {
            let range = NSRange(s.startIndex..<s.endIndex, in: s)
            s = regex.stringByReplacingMatches(in: s, options: [], range: range, withTemplate: "")
        }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? title : trimmed
    }

    private static func primaryArtistName(_ artist: String) -> String {
        let separators = [" feat. ", " ft. ", " featuring ", ", "]
        let lower = artist.lowercased()
        for sep in separators {
            if let range = lower.range(of: sep) {
                let prefix = String(artist[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !prefix.isEmpty { return prefix }
            }
        }
        return artist
    }

    // MARK: - Native TTML Word/Syllable Parser
    static func parseTTML(_ raw: String, expectedDuration: Double = 0) -> SyncedLyrics? {
        guard let data = raw.data(using: .utf8) else { return nil }
        let delegate = TTMLParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else { return nil }

        // Guard against grabbing a wildly different cut (e.g., extended vs radio edit)
        if expectedDuration > 0, let bodyDur = delegate.bodyDuration, bodyDur > 0 {
            if abs(bodyDur - expectedDuration) > 10.0 {
                return nil
            }
        }

        let sortedLines = delegate.lines.sorted { $0.time < $1.time }
        guard !sortedLines.isEmpty else { return nil }

        // Insert calm empty break markers across 4s+ instrumental gaps so the last line fades out cleanly
        var finalLines: [LyricLine] = []
        finalLines.reserveCapacity(sortedLines.count + 8)
        for i in 0..<sortedLines.count {
            let cur = sortedLines[i]
            finalLines.append(cur)
            if let end = cur.endTime {
                let nextStart = (i + 1 < sortedLines.count) ? sortedLines[i + 1].time : (delegate.bodyDuration ?? (end + 10.0))
                if nextStart - end >= 4.0 {
                    finalLines.append(LyricLine(time: end + 1.35, endTime: nil, text: "", words: []))
                }
            }
        }

        let hasWordSync = finalLines.contains(where: { $0.isWordSynced })
        return SyncedLyrics(lines: finalLines, instrumental: false, isWordSynced: hasWordSync)
    }

    private final class TTMLParserDelegate: NSObject, XMLParserDelegate {
        var bodyDuration: Double? = nil
        var lines: [LyricLine] = []

        private var inParagraph = false
        private var pBegin: Double = 0
        private var pEnd: Double? = nil
        private var pWords: [LyricWord] = []
        private var pDirectText = ""

        private var bgDepth = 0
        private var inWordSpan = false
        private var wordBegin: Double = 0
        private var wordEnd: Double = 0
        private var wordBuffer = ""
        private var pendingGapSpace = false

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let local = Self.localName(elementName)

            if local == "body" {
                if let durStr = attributeDict["dur"], let dur = Self.parseTimestamp(durStr) {
                    bodyDuration = dur
                }
                return
            }

            if local == "p" {
                if let bStr = attributeDict["begin"], let b = Self.parseTimestamp(bStr) {
                    inParagraph = true
                    pBegin = b
                    pEnd = attributeDict["end"].flatMap(Self.parseTimestamp)
                    pWords = []
                    pDirectText = ""
                    bgDepth = 0
                    inWordSpan = false
                    pendingGapSpace = false
                }
                return
            }

            guard inParagraph else { return }

            if local == "span" {
                let role = attributeDict["ttm:role"] ?? attributeDict["role"] ?? ""
                if bgDepth > 0 || role == "x-bg" || role == "x-translation" || role == "x-roman" {
                    bgDepth += 1
                    return
                }

                if let bStr = attributeDict["begin"], let b = Self.parseTimestamp(bStr) {
                    // Apply any whitespace seen between the previous </span> and this <span>
                    if pendingGapSpace, !pWords.isEmpty {
                        let last = pWords[pWords.count - 1]
                        pWords[pWords.count - 1] = LyricWord(
                            startTime: last.startTime,
                            endTime: last.endTime,
                            text: last.text,
                            trailingSpace: true
                        )
                    }
                    pendingGapSpace = false
                    inWordSpan = true
                    wordBegin = b
                    wordEnd = attributeDict["end"].flatMap(Self.parseTimestamp) ?? (b + 0.35)
                    wordBuffer = ""
                }
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard inParagraph, bgDepth == 0 else { return }
            if inWordSpan {
                wordBuffer.append(string)
            } else {
                if !pWords.isEmpty {
                    if string.contains(where: { $0.isWhitespace }) {
                        pendingGapSpace = true
                    }
                } else {
                    pDirectText.append(string)
                }
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let local = Self.localName(elementName)

            if local == "span", inParagraph {
                if bgDepth > 0 {
                    bgDepth -= 1
                    return
                }
                if inWordSpan {
                    inWordSpan = false
                    let hasTrailingWS = wordBuffer.last?.isWhitespace ?? false
                    let cleaned = wordBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty {
                        pWords.append(LyricWord(
                            startTime: wordBegin,
                            endTime: max(wordEnd, wordBegin + 0.06),
                            text: cleaned,
                            trailingSpace: hasTrailingWS
                        ))
                    }
                    wordBuffer = ""
                }
                return
            }

            if local == "p", inParagraph {
                inParagraph = false
                if !pWords.isEmpty {
                    // Ensure final word has no dangling trailing space
                    let last = pWords[pWords.count - 1]
                    if last.trailingSpace {
                        pWords[pWords.count - 1] = LyricWord(
                            startTime: last.startTime,
                            endTime: last.endTime,
                            text: last.text,
                            trailingSpace: false
                        )
                    }
                    var fullText = ""
                    for w in pWords {
                        fullText.append(w.text)
                        if w.trailingSpace { fullText.append(" ") }
                    }
                    let lineStart = min(pBegin, pWords[0].startTime)
                    let lineEnd = pEnd ?? pWords.last?.endTime
                    lines.append(LyricLine(time: lineStart, endTime: lineEnd, text: fullText, words: pWords))
                } else {
                    let collapsed: String
                    if let regex = LyricsProvider.whitespaceRegex {
                        let range = NSRange(pDirectText.startIndex..<pDirectText.endIndex, in: pDirectText)
                        collapsed = regex.stringByReplacingMatches(in: pDirectText, options: [], range: range, withTemplate: " ")
                    } else {
                        collapsed = pDirectText
                    }
                    let trimmed = collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        lines.append(LyricLine(time: pBegin, endTime: pEnd, text: trimmed, words: []))
                    }
                }
                pWords = []
                pDirectText = ""
            }
        }

        private static func localName(_ name: String) -> String {
            if let idx = name.lastIndex(of: ":") {
                return String(name[name.index(after: idx)...]).lowercased()
            }
            return name.lowercased()
        }

        /// Parses TTML timestamps: `ss.fff`, `mm:ss.fff`, `hh:mm:ss.fff`, or `ss.fffs`.
        static func parseTimestamp(_ raw: String) -> Double? {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.hasSuffix("s") {
                s.removeLast()
            }
            let parts = s.split(separator: ":")
            switch parts.count {
            case 1:
                return Double(parts[0])
            case 2:
                guard let m = Double(parts[0]), let sec = Double(parts[1]) else { return nil }
                return m * 60.0 + sec
            case 3:
                guard let h = Double(parts[0]), let m = Double(parts[1]), let sec = Double(parts[2]) else { return nil }
                return h * 3600.0 + m * 60.0 + sec
            default:
                return nil
            }
        }
    }

    // MARK: - LRC Parser (Line-Synced Fallback)
    /// Parses standard LRC synced lyrics supporting `[mm:ss.xx]`, `[mm:ss.xxx]`, `[mm:ss]`,
    /// multi-timestamp lines (`[00:12.00][01:02.00] Chorus`), and `[offset:+/-ms]`.
    static func parseLRC(_ raw: String) -> [LyricLine] {
        guard let tagRegex = lrcTagRegex else {
            return []
        }

        var offsetSec: Double = 0.0
        var parsed: [LyricLine] = []

        raw.enumerateLines { rawLine, _ in
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { return }

            if line.lowercased().hasPrefix("[offset:"), line.hasSuffix("]") {
                let inner = line.dropFirst(8).dropLast()
                if let ms = Double(inner.trimmingCharacters(in: .whitespaces)) {
                    offsetSec = -ms / 1000.0
                }
                return
            }

            let nsLine = line as NSString
            let fullRange = NSRange(location: 0, length: nsLine.length)
            let matches = tagRegex.matches(in: line, options: [], range: fullRange)
            guard !matches.isEmpty else { return }

            let lastEnd = matches.last!.range.location + matches.last!.range.length
            let text = nsLine.substring(from: lastEnd)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            for m in matches {
                guard m.numberOfRanges >= 3 else { continue }
                let minStr = nsLine.substring(with: m.range(at: 1))
                let secStr = nsLine.substring(with: m.range(at: 2))
                guard let mins = Double(minStr), let secs = Double(secStr) else { continue }

                var frac: Double = 0
                if m.numberOfRanges >= 4 && m.range(at: 3).location != NSNotFound {
                    let fracStr = nsLine.substring(with: m.range(at: 3))
                    if let fVal = Double(fracStr) {
                        switch fracStr.count {
                        case 1: frac = fVal / 10.0
                        case 2: frac = fVal / 100.0
                        default: frac = fVal / 1000.0
                        }
                    }
                }
                let t = max(0, mins * 60.0 + secs + frac + offsetSec)
                parsed.append(LyricLine(time: t, endTime: nil, text: text, words: []))
            }
        }

        parsed.sort { a, b in
            if abs(a.time - b.time) < 0.001 {
                return a.text.isEmpty && !b.text.isEmpty
            }
            return a.time < b.time
        }

        var deduped: [LyricLine] = []
        deduped.reserveCapacity(parsed.count)
        for item in parsed {
            if let last = deduped.last, abs(last.time - item.time) < 0.001 {
                deduped[deduped.count - 1] = item
            } else {
                deduped.append(item)
            }
        }
        return deduped
    }
}
