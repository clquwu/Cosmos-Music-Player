//
//  LyricsProviders.swift
//  Cosmos Music Player
//
//  Online lyrics providers (Unison, LyricsPlus, Lrc.Red, NetEase, QQ Music, KuGou),
//  shared track-matching scorer, and TTML parser.
//

import Foundation

/// Metadata needed to look up lyrics for a track from an online source.
struct LyricsLookupQuery: Sendable {
    let title: String
    let artist: String
    let album: String?
    /// Track running time in seconds, or 0 when unknown.
    let duration: Double
}

/// Shared track-matching scorer used across search-based lyrics providers so
/// remixes, live cuts, covers and wrong tracks are filtered consistently.
enum LyricsMatchScorer {
    /// Below this a candidate is not this song, and showing it would be worse
    /// than showing nothing.
    static let minimumMatchScore = 0.62
    /// Good enough to stop looking for a better one.
    static let confidentMatchScore = 0.85
    /// How far a synced record's running time may stray from ours before its
    /// timestamps are unusable.
    static let syncedDurationTolerance: TimeInterval = 4

    static func isSyncCompatible(_ candidate: Double, _ target: Double) -> Bool {
        guard target > 0, candidate > 0 else { return true }
        return abs(candidate - target) <= syncedDurationTolerance
    }

    static func syncedBonus(hasSynced: Bool, candidateDuration: Double, targetDuration: Double) -> Double {
        guard hasSynced else { return 0 }
        guard targetDuration > 0, candidateDuration > 0 else { return 0.15 }
        return abs(candidateDuration - targetDuration) <= 2 ? 0.15 : 0
    }

    static func matchScore(
        candidateTitle: String,
        candidateArtist: String,
        candidateAlbum: String?,
        candidateDuration: Double,
        targetTitle: String,
        targetArtist: String,
        targetAlbum: String?,
        targetDuration: Double
    ) -> Double {
        let titleScore = similarity(candidateTitle, targetTitle)
        let artistScore = artistSimilarity(candidateArtist, targetArtist)

        // A different artist is a different song, whatever the title says.
        guard artistScore >= 0.5 else { return 0 }

        // Nor is a title with essentially nothing in common, however well the
        // artist and the running time line up.
        guard titleScore >= 0.34 else { return 0 }

        // A recording this far from ours is a different one: a live take, an
        // extended mix, or simply the wrong entry.
        if targetDuration > 0, candidateDuration > 0, abs(candidateDuration - targetDuration) > 25 {
            return 0
        }

        var score = titleScore * 0.45 + artistScore * 0.35 + durationScore(candidateDuration, targetDuration) * 0.20

        if let targetAlbum, !targetAlbum.isEmpty,
           let candidateAlbum, !candidateAlbum.isEmpty,
           similarity(candidateAlbum, targetAlbum) >= 0.8 {
            score += 0.05
        }

        return min(score, 1)
    }

    static func durationScore(_ candidate: Double, _ target: Double) -> Double {
        guard target > 0, candidate > 0 else { return 0.5 }

        let delta = abs(candidate - target)
        if delta <= 2 { return 1 }
        if delta >= 15 { return 0 }
        return 1 - ((delta - 2) / 13)
    }

    /// Compares artist strings while also accepting a multi-artist list where
    /// one of the listed artists matches (common on NetEase / QQ / KuGou).
    static func artistSimilarity(_ candidate: String, _ target: String) -> Double {
        var best = similarity(candidate, target)
        if best >= 0.9 { return best }

        let separators = CharacterSet(charactersIn: "/、,&;")
        let parts = candidate
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        for part in parts {
            best = max(best, similarity(part, target))
        }
        return best
    }

    /// 1 for the same string once decoration is discounted, tapering to 0.
    static func similarity(_ lhs: String, _ rhs: String) -> Double {
        let a = matchKey(lhs)
        let b = matchKey(rhs)

        guard !a.isEmpty, !b.isEmpty else { return 0 }
        if a == b { return 1 }

        let aTokens = Set(a.split(separator: " "))
        let bTokens = Set(b.split(separator: " "))
        guard !aTokens.isEmpty, !bTokens.isEmpty else { return 0 }

        // One title containing the other is the normal shape of "Song" vs
        // "Song (Radio Edit)" once the parenthetical survived stripping.
        if aTokens.isSubset(of: bTokens) || bTokens.isSubset(of: aTokens) {
            return 0.9
        }

        let overlap = Double(aTokens.intersection(bTokens).count)
        return overlap / Double(aTokens.union(bTokens).count)
    }

    /// Comparison form of a title or artist: lower-cased, accent-folded, and
    /// stripped of decoration (featured artists, remaster/edition markers).
    static func matchKey(_ raw: String) -> String {
        var value = raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)

        // "feat." in any of its spellings, to the end of its clause.
        value = value.replacingOccurrences(
            of: #"[\(\[]?\s*(feat|ft|featuring|with)\.?\s+[^\)\]]*[\)\]]?"#,
            with: " ",
            options: [.regularExpression]
        )

        // Trailing edition markers, whether parenthesised or after a dash.
        value = value.replacingOccurrences(
            of: #"[\(\[\-]\s*[^\)\]]*\b(remaster(ed)?|remix|version|edit|mono|stereo|deluxe|bonus|live|instrumental|explicit|clean|anniversary|expanded|reissue)\b[^\)\]]*[\)\]]?"#,
            with: " ",
            options: [.regularExpression]
        )

        // Everything that is not a letter, digit or space, then collapse runs.
        value = value.replacingOccurrences(of: #"[^\p{L}\p{N}\s]"#, with: " ", options: [.regularExpression])
        value = value.replacingOccurrences(of: #"\s+"#, with: " ", options: [.regularExpression])

        return value.trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - TTML Parser

/// Parses Apple Music / Better Lyrics TTML documents into time-ordered
/// `LyricsLine` values, preserving word/syllable timings when present.
enum TTMLParser {
    static func looksLikeTTML(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<") else { return false }
        let lower = trimmed.prefix(512).lowercased()
        return lower.contains("<tt") || lower.contains("<body") || lower.contains("<p ")
    }

    static func parse(_ xml: String) -> [LyricsLine] {
        guard let data = xml.data(using: .utf8) else { return [] }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        guard parser.parse() else { return [] }
        return delegate.lines
            .enumerated()
            .sorted { lhs, rhs in
                let l = lhs.element.timestamp ?? 0
                let r = rhs.element.timestamp ?? 0
                return l == r ? lhs.offset < rhs.offset : l < r
            }
            .map(\.element)
    }

    /// Parses TTML clock/offset timestamps:
    /// `hh:mm:ss.fff`, `mm:ss.fff`, `ss.fff`, `12.34s`, `12345ms`.
    static func parseTimestamp(_ raw: String?) -> TimeInterval? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasSuffix("ms"), let value = Double(trimmed.dropLast(2)), value.isFinite {
            return max(0, value / 1000.0)
        }
        if trimmed.hasSuffix("s"), let value = Double(trimmed.dropLast(1)), value.isFinite {
            return max(0, value)
        }

        let parts = trimmed.split(separator: ":")
        switch parts.count {
        case 1:
            guard let seconds = Double(parts[0]), seconds.isFinite else { return nil }
            return max(0, seconds)
        case 2:
            guard let minutes = Double(parts[0]), minutes.isFinite,
                  let seconds = Double(parts[1]), seconds.isFinite else { return nil }
            return max(0, minutes * 60 + seconds)
        case 3:
            guard let hours = Double(parts[0]), hours.isFinite,
                  let minutes = Double(parts[1]), minutes.isFinite,
                  let seconds = Double(parts[2]), seconds.isFinite else { return nil }
            return max(0, hours * 3600 + minutes * 60 + seconds)
        default:
            return nil
        }
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var lines: [LyricsLine] = []

        private var ignoredDepth = 0
        private var inParagraph = false
        private var pBegin: TimeInterval?
        private var pEnd: TimeInterval?
        private var pText = ""

        private struct SpanFrame {
            let begin: TimeInterval?
            let end: TimeInterval?
            var hasChildSpan: Bool
            var text: String
        }
        private var spanStack: [SpanFrame] = []
        private var collectedWords: [(begin: TimeInterval, end: TimeInterval?, text: String)] = []
        /// Inter-span whitespace seen immediately after a closed leaf span,
        /// attached to that span's text so words do not run together.
        private var pendingInterSpanText = ""

        private static func localName(_ elementName: String) -> String {
            if let colon = elementName.lastIndex(of: ":") {
                return String(elementName[elementName.index(after: colon)...]).lowercased()
            }
            return elementName.lowercased()
        }

        private static func attribute(_ name: String, in attributes: [String: String]) -> String? {
            if let direct = attributes[name] { return direct }
            let suffix = ":\(name)"
            return attributes.first { $0.key.lowercased() == name || $0.key.lowercased().hasSuffix(suffix) }?.value
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let name = Self.localName(elementName)

            if ignoredDepth > 0 {
                ignoredDepth += 1
                return
            }

            if name == "head" || name == "metadata" || name == "styling" || name == "layout" {
                ignoredDepth = 1
                return
            }

            if name == "p" {
                inParagraph = true
                pBegin = TTMLParser.parseTimestamp(Self.attribute("begin", in: attributeDict))
                pEnd = TTMLParser.parseTimestamp(Self.attribute("end", in: attributeDict))
                pText = ""
                spanStack.removeAll()
                collectedWords.removeAll()
                pendingInterSpanText = ""
                return
            }

            guard inParagraph else { return }

            if name == "br" {
                pText.append(" ")
                return
            }

            if name == "span" {
                // Skip translation/transliteration spans embedded inline inside <p>.
                if let role = Self.attribute("role", in: attributeDict)?.lowercased(),
                   role == "x-translation" || role == "x-roman" {
                    ignoredDepth = 1
                    return
                }

                // Flush inter-span whitespace onto the previous collected word.
                if !pendingInterSpanText.isEmpty, !collectedWords.isEmpty {
                    collectedWords[collectedWords.count - 1].text += pendingInterSpanText
                    pendingInterSpanText = ""
                }

                if !spanStack.isEmpty {
                    spanStack[spanStack.count - 1].hasChildSpan = true
                }
                let begin = TTMLParser.parseTimestamp(Self.attribute("begin", in: attributeDict))
                let end = TTMLParser.parseTimestamp(Self.attribute("end", in: attributeDict))
                spanStack.append(SpanFrame(begin: begin, end: end, hasChildSpan: false, text: ""))
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard ignoredDepth == 0, inParagraph else { return }

            if !spanStack.isEmpty {
                spanStack[spanStack.count - 1].text += string
            } else {
                pText += string
                if !collectedWords.isEmpty {
                    pendingInterSpanText += string
                }
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let name = Self.localName(elementName)

            if ignoredDepth > 0 {
                ignoredDepth -= 1
                return
            }

            guard inParagraph else { return }

            if name == "span", let frame = spanStack.popLast() {
                if !frame.hasChildSpan {
                    pText += frame.text
                    if let begin = frame.begin, !frame.text.isEmpty {
                        collectedWords.append((begin: begin, end: frame.end, text: frame.text))
                    }
                } else if !frame.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    pText += frame.text
                }
                return
            }

            if name == "p" {
                defer {
                    inParagraph = false
                    spanStack.removeAll()
                    collectedWords.removeAll()
                    pendingInterSpanText = ""
                }

                let normalizedText = pText
                    .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                guard !normalizedText.isEmpty else { return }

                let lineTimestamp = pBegin ?? collectedWords.first?.begin
                guard let lineTimestamp else { return }

                var lyricsWords: [LyricsWord]? = nil
                if !collectedWords.isEmpty {
                    var built = collectedWords.map { LyricsWord(timestamp: $0.begin, text: $0.text) }
                    if let lastEnd = collectedWords.last?.end ?? pEnd,
                       let lastBegin = collectedWords.last?.begin,
                       lastEnd > lastBegin {
                        built.append(LyricsWord(timestamp: lastEnd, text: ""))
                    }
                    lyricsWords = built
                }

                lines.append(LyricsLine(timestamp: lineTimestamp, text: normalizedText, words: lyricsWords))
            }
        }
    }
}

// MARK: - Text Helpers

enum LyricsTextUtilities {
    /// Unescapes common HTML/XML character entities that QQ Music and XML
    /// sources include inside LRC payloads.
    static func unescapeHTML(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var result = text
        let entities: [(String, String)] = [
            ("&apos;", "'"),
            ("&#39;", "'"),
            ("&#x27;", "'"),
            ("&quot;", "\""),
            ("&#34;", "\""),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&nbsp;", " "),
            ("&#10;", "\n"),
            ("&#13;", ""),
            ("&amp;", "&")
        ]
        for (entity, replacement) in entities {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        return result
    }

    /// Detects Chinese/provider placeholder strings that mean a track is
    /// instrumental rather than carrying real lyrics.
    static func isInstrumentalPlaceholder(_ text: String) -> Bool {
        let stripped = text
            .replacingOccurrences(of: #"\[[^\]]*\]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return false }
        let markers = [
            "纯音乐，请欣赏",
            "纯音乐,请欣赏",
            "此歌曲为没有填词的纯音乐",
            "纯音乐，敬请欣赏"
        ]
        return markers.contains(where: stripped.contains) && stripped.count < 80
    }

    /// True when multiple lines all share the exact same timestamp (usually 0),
    /// meaning the file has dummy LRC tags rather than real timing.
    static func hasFlatTimestamps(_ lines: [LyricsLine]) -> Bool {
        guard lines.count >= 2 else { return false }
        let stamps = lines.compactMap(\.timestamp)
        guard stamps.count >= 2, let first = stamps.first else { return false }
        return stamps.allSatisfy { abs($0 - first) < 0.001 }
    }

    /// Builds a `Lyrics` value from raw TTML, LRC, or plain text, demoting
    /// flat-timestamped LRC to plain text.
    static func parseAuto(
        _ rawText: String,
        source: Lyrics.LyricsSource,
        parseLRC: (String) -> [LyricsLine]
    ) -> Lyrics? {
        let cleaned = unescapeHTML(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        if isInstrumentalPlaceholder(cleaned) {
            return Lyrics(plainLyrics: "", syncedLyrics: [], isInstrumental: true, source: source)
        }

        if TTMLParser.looksLikeTTML(cleaned) {
            let lines = TTMLParser.parse(cleaned)
            guard !lines.isEmpty else { return nil }
            let plain = lines.map(\.text).joined(separator: "\n")
            if hasFlatTimestamps(lines) {
                return Lyrics(plainLyrics: plain, syncedLyrics: [], isInstrumental: false, source: source)
            }
            return Lyrics(plainLyrics: plain, syncedLyrics: lines, isInstrumental: false, source: source)
        }

        let timestampPattern = #"\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]"#
        if cleaned.range(of: timestampPattern, options: .regularExpression) != nil {
            let lines = parseLRC(cleaned)
            guard !lines.isEmpty else { return nil }
            let plain = lines.map(\.text).joined(separator: "\n")
            if hasFlatTimestamps(lines) {
                return Lyrics(plainLyrics: plain, syncedLyrics: [], isInstrumental: false, source: source)
            }
            return Lyrics(plainLyrics: plain, syncedLyrics: lines, isInstrumental: false, source: source)
        }

        return Lyrics(plainLyrics: cleaned, syncedLyrics: [], isInstrumental: false, source: source)
    }
}

// MARK: - Online Provider Clients

enum OnlineLyricsProviders {
    static let userAgent = "Cosmos Music Player/1.3.0 (https://github.com/clquwu/Cosmos-Music-Player)"
    static let requestTimeout: TimeInterval = 8

    enum FetchResult: Sendable {
        case found(Lyrics)
        case noMatch
        case unreachable
    }

    // MARK: HTTP Helpers

    private enum HTTPResult {
        case ok(Data)
        case notFound
        case unreachable
    }

    private static func requestData(
        url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval = requestTimeout
    ) async -> HTTPResult {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = timeout
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .unreachable }
            if http.statusCode == 404 { return .notFound }
            if http.statusCode == 429 || (500...599).contains(http.statusCode) {
                return .unreachable
            }
            guard http.statusCode == 200 else { return .notFound }
            return .ok(data)
        } catch {
            return .unreachable
        }
    }

    private static func decode<T: Decodable>(_ type: T.Type, from data: Data) -> T? {
        try? JSONDecoder().decode(type, from: data)
    }

    private static func formEncoded(_ pairs: [(String, String)]) -> Data? {
        var components = URLComponents()
        components.queryItems = pairs.map { URLQueryItem(name: $0.0, value: $0.1) }
        return components.percentEncodedQuery?.data(using: .utf8)
    }

    // MARK: 1. Unison (Better Lyrics crowdsourced database)

    private struct UnisonResponse: Decodable {
        let success: Bool?
        let data: UnisonData?
    }

    private struct UnisonData: Decodable {
        let lyrics: String?
        let format: String?
        let song: String?
        let artist: String?
        let album: String?
    }

    static func fetchUnison(
        query: LyricsLookupQuery,
        parseLRC: (String) -> [LyricsLine]
    ) async -> FetchResult {
        var components = URLComponents(string: "https://unison.betterlyrics.org/lyrics")
        var items = [
            URLQueryItem(name: "song", value: query.title),
            URLQueryItem(name: "artist", value: query.artist)
        ]
        if query.duration > 0 {
            items.append(URLQueryItem(name: "duration", value: String(Int(query.duration.rounded()))))
        }
        components?.queryItems = items
        guard let url = components?.url else { return .noMatch }

        switch await requestData(url: url) {
        case .unreachable: return .unreachable
        case .notFound: return .noMatch
        case .ok(let data):
            guard let response = decode(UnisonResponse.self, from: data),
                  let payload = response.data,
                  let raw = payload.lyrics?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else {
                return .noMatch
            }

            if payload.format?.lowercased() == "plain" {
                return .found(Lyrics(plainLyrics: raw, syncedLyrics: [], isInstrumental: false, source: .unison))
            }

            guard let parsed = LyricsTextUtilities.parseAuto(raw, source: .unison, parseLRC: parseLRC) else {
                return .noMatch
            }
            return .found(parsed)
        }
    }

    // MARK: 2. LyricsPlus (KPOE / YouLy+ backend)

    private struct KpoeResponse: Decodable {
        let type: String?
        let metadata: KpoeMetadata?
        let lyrics: [KpoeLine]?
    }

    private struct KpoeMetadata: Decodable {
        let source: String?
        let title: String?
        let artist: String?
        let album: String?
    }

    private struct KpoeLine: Decodable {
        let time: Double?
        let duration: Double?
        let text: String?
        let syllabus: [KpoeSyllable]?
    }

    private struct KpoeSyllable: Decodable {
        let time: Double?
        let duration: Double?
        let text: String?
    }

    static func parseKpoeResponse(_ data: Data) -> Lyrics? {
        guard let response = decode(KpoeResponse.self, from: data),
              let rawLines = response.lyrics,
              !rawLines.isEmpty else {
            return nil
        }

        let isStatic = response.type?.lowercased() == "static"
        var parsedLines: [LyricsLine] = []

        for item in rawLines {
            let lineText = (item.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !lineText.isEmpty else { continue }

            let startSec = max(0, (item.time ?? 0) / 1000.0)
            var words: [LyricsWord]? = nil

            if !isStatic, let syllabus = item.syllabus, !syllabus.isEmpty {
                var built: [LyricsWord] = []
                for syl in syllabus {
                    guard let t = syl.time, let text = syl.text, !text.isEmpty else { continue }
                    built.append(LyricsWord(timestamp: max(0, t / 1000.0), text: text))
                }
                if let last = syllabus.last, let lastTime = last.time, let lastDur = last.duration, lastDur > 0 {
                    built.append(LyricsWord(timestamp: max(0, (lastTime + lastDur) / 1000.0), text: ""))
                }
                if !built.isEmpty {
                    words = built
                }
            }

            parsedLines.append(LyricsLine(
                timestamp: isStatic ? nil : startSec,
                text: lineText,
                words: words
            ))
        }

        guard !parsedLines.isEmpty else { return nil }
        let plain = parsedLines.map(\.text).joined(separator: "\n")

        if isStatic || LyricsTextUtilities.hasFlatTimestamps(parsedLines) {
            return Lyrics(plainLyrics: plain, syncedLyrics: [], isInstrumental: false, source: .lyricsPlus)
        }

        let sorted = parsedLines.enumerated().sorted { lhs, rhs in
            let l = lhs.element.timestamp ?? 0
            let r = rhs.element.timestamp ?? 0
            return l == r ? lhs.offset < rhs.offset : l < r
        }.map(\.element)

        return Lyrics(plainLyrics: plain, syncedLyrics: sorted, isInstrumental: false, source: .lyricsPlus)
    }

    static func fetchLyricsPlus(query: LyricsLookupQuery) async -> FetchResult {
        var components = URLComponents(string: "https://lyricsplus.binimum.org/v2/lyrics/get")
        var items = [
            URLQueryItem(name: "title", value: query.title),
            URLQueryItem(name: "artist", value: query.artist)
        ]
        if let album = query.album, !album.isEmpty {
            items.append(URLQueryItem(name: "album", value: album))
        }
        if query.duration > 0 {
            items.append(URLQueryItem(name: "duration", value: String(Int(query.duration.rounded()))))
        }
        components?.queryItems = items
        guard let url = components?.url else { return .noMatch }

        switch await requestData(url: url) {
        case .unreachable: return .unreachable
        case .notFound: return .noMatch
        case .ok(let data):
            guard let lyrics = parseKpoeResponse(data) else { return .noMatch }
            return .found(lyrics)
        }
    }

    // MARK: 3. Lrc.Red

    private struct LrcRedSearchResponse: Decodable {
        let hits: [LrcRedHit]?
    }

    struct LrcRedHit: Decodable, Sendable {
        let isrc: String
        let title: String?
        let artist: String?
        let album: String?
        let duration: Double?
    }

    static func searchLrcRed(query: LyricsLookupQuery) async -> (hits: [LrcRedHit], reached: Bool) {
        var components = URLComponents(string: "https://lrc.red/search.json")
        components?.queryItems = [URLQueryItem(name: "q", value: "\(query.title) \(query.artist)")]
        guard let url = components?.url else { return ([], false) }

        switch await requestData(url: url) {
        case .unreachable: return ([], false)
        case .notFound: return ([], true)
        case .ok(let data):
            let response = decode(LrcRedSearchResponse.self, from: data)
            return (response?.hits ?? [], true)
        }
    }

    static func fetchLrcRedLyrics(
        isrc: String,
        parseLRC: (String) -> [LyricsLine]
    ) async -> FetchResult {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let sanitized = isrc.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sanitized.isEmpty,
              let encoded = sanitized.addingPercentEncoding(withAllowedCharacters: allowed),
              let url = URL(string: "https://lrc.red/s/\(encoded).lrc") else {
            return .noMatch
        }

        switch await requestData(url: url) {
        case .unreachable: return .unreachable
        case .notFound: return .noMatch
        case .ok(let data):
            guard let raw = String(data: data, encoding: .utf8),
                  let lyrics = LyricsTextUtilities.parseAuto(raw, source: .lrcRed, parseLRC: parseLRC) else {
                return .noMatch
            }
            return .found(lyrics)
        }
    }

    static func fetchLrcRed(
        query: LyricsLookupQuery,
        parseLRC: (String) -> [LyricsLine]
    ) async -> FetchResult {
        let (hits, reached) = await searchLrcRed(query: query)
        guard !hits.isEmpty else { return reached ? .noMatch : .unreachable }

        var best: (hit: LrcRedHit, score: Double)?
        for hit in hits {
            let duration = hit.duration ?? 0
            let score = LyricsMatchScorer.matchScore(
                candidateTitle: hit.title ?? "",
                candidateArtist: hit.artist ?? "",
                candidateAlbum: hit.album,
                candidateDuration: duration,
                targetTitle: query.title,
                targetArtist: query.artist,
                targetAlbum: query.album,
                targetDuration: query.duration
            )
            guard score >= LyricsMatchScorer.minimumMatchScore else { continue }
            guard LyricsMatchScorer.isSyncCompatible(duration, query.duration) else { continue }
            if best == nil || score > best!.score {
                best = (hit, score)
            }
        }

        guard let best else { return .noMatch }
        return await fetchLrcRedLyrics(isrc: best.hit.isrc, parseLRC: parseLRC)
    }

    // MARK: 4. NetEase Cloud Music

    private struct NetEaseSearchResponse: Decodable {
        let result: NetEaseSearchResult?
    }

    private struct NetEaseSearchResult: Decodable {
        let songs: [NetEaseSong]?
    }

    struct NetEaseSong: Decodable, Sendable {
        let id: Int
        let name: String
        let artists: [NetEaseNamed]?
        let album: NetEaseNamed?
        /// Duration in milliseconds.
        let duration: Double?

        var artistName: String {
            (artists ?? []).map(\.name).joined(separator: ", ")
        }

        var durationSeconds: Double {
            (duration ?? 0) / 1000.0
        }
    }

    struct NetEaseNamed: Decodable, Sendable {
        let name: String
    }

    private struct NetEaseLyricResponse: Decodable {
        let lrc: NetEaseLyricField?
        let nolyric: Bool?
    }

    private struct NetEaseLyricField: Decodable {
        let lyric: String?
    }

    private static let netEaseHeaders = [
        "Referer": "https://music.163.com/",
        "Content-Type": "application/x-www-form-urlencoded"
    ]

    static func searchNetEase(query: LyricsLookupQuery) async -> (songs: [NetEaseSong], reached: Bool) {
        guard let url = URL(string: "https://music.163.com/api/search/get"),
              let body = formEncoded([
                  ("s", "\(query.title) \(query.artist)"),
                  ("type", "1"),
                  ("limit", "10"),
                  ("offset", "0")
              ]) else {
            return ([], false)
        }

        switch await requestData(url: url, method: "POST", headers: netEaseHeaders, body: body) {
        case .unreachable: return ([], false)
        case .notFound: return ([], true)
        case .ok(let data):
            let response = decode(NetEaseSearchResponse.self, from: data)
            return (response?.result?.songs ?? [], true)
        }
    }

    static func fetchNetEaseLyrics(
        songId: Int,
        dropSynced: Bool = false,
        parseLRC: (String) -> [LyricsLine]
    ) async -> FetchResult {
        guard let url = URL(string: "https://music.163.com/api/song/lyric?id=\(songId)&lv=1&kv=1&tv=-1") else {
            return .noMatch
        }

        switch await requestData(url: url, headers: ["Referer": "https://music.163.com/"]) {
        case .unreachable: return .unreachable
        case .notFound: return .noMatch
        case .ok(let data):
            guard let response = decode(NetEaseLyricResponse.self, from: data) else {
                return .noMatch
            }
            if response.nolyric == true {
                return .found(Lyrics(plainLyrics: "", syncedLyrics: [], isInstrumental: true, source: .netease))
            }
            guard let raw = response.lrc?.lyric, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let parsed = LyricsTextUtilities.parseAuto(raw, source: .netease, parseLRC: parseLRC) else {
                return .noMatch
            }
            if dropSynced && !parsed.syncedLyrics.isEmpty {
                return .found(Lyrics(plainLyrics: parsed.plainLyrics, syncedLyrics: [], isInstrumental: parsed.isInstrumental, source: .netease))
            }
            return .found(parsed)
        }
    }

    static func fetchNetEase(
        query: LyricsLookupQuery,
        parseLRC: (String) -> [LyricsLine]
    ) async -> FetchResult {
        let (songs, reached) = await searchNetEase(query: query)
        guard !songs.isEmpty else { return reached ? .noMatch : .unreachable }

        let ranked = songs.compactMap { song -> (song: NetEaseSong, score: Double, syncCompatible: Bool)? in
            let dur = song.durationSeconds
            let score = LyricsMatchScorer.matchScore(
                candidateTitle: song.name,
                candidateArtist: song.artistName,
                candidateAlbum: song.album?.name,
                candidateDuration: dur,
                targetTitle: query.title,
                targetArtist: query.artist,
                targetAlbum: query.album,
                targetDuration: query.duration
            )
            guard score >= LyricsMatchScorer.minimumMatchScore else { return nil }
            let syncOk = LyricsMatchScorer.isSyncCompatible(dur, query.duration)
            let weighted = score + (syncOk ? 0.15 : 0)
            return (song, weighted, syncOk)
        }.sorted { $0.score > $1.score }

        var fallbackPlain: Lyrics?
        for item in ranked.prefix(3) {
            switch await fetchNetEaseLyrics(songId: item.song.id, dropSynced: !item.syncCompatible, parseLRC: parseLRC) {
            case .found(let lyrics):
                if !lyrics.syncedLyrics.isEmpty || lyrics.isInstrumental {
                    return .found(lyrics)
                }
                fallbackPlain = fallbackPlain ?? lyrics
            case .noMatch, .unreachable:
                continue
            }
        }

        if let fallbackPlain { return .found(fallbackPlain) }
        return .noMatch
    }

    // MARK: 5. QQ Music

    private struct QQSmartboxResponse: Decodable {
        let data: QQSmartboxData?
    }

    private struct QQSmartboxData: Decodable {
        let song: QQSmartboxSongs?
    }

    private struct QQSmartboxSongs: Decodable {
        let itemlist: [QQSmartboxItem]?
    }

    private struct QQSmartboxItem: Decodable {
        let mid: String?
    }

    private struct QQDetailResponse: Decodable {
        let data: [QQSongDetail]?
    }

    struct QQSongDetail: Decodable, Sendable {
        let mid: String
        let name: String
        let singer: [QQNamed]?
        let album: QQNamed?
        /// Duration in whole seconds.
        let interval: Double?

        var artistName: String {
            (singer ?? []).map(\.name).joined(separator: ", ")
        }
    }

    struct QQNamed: Decodable, Sendable {
        let name: String
    }

    private struct QQLyricResponse: Decodable {
        let lyric: String?
    }

    private static let qqHeaders = ["Referer": "https://y.qq.com/"]

    static func searchQQMusic(query: LyricsLookupQuery) async -> (songs: [QQSongDetail], reached: Bool) {
        var smartComponents = URLComponents(string: "https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg")
        smartComponents?.queryItems = [
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "key", value: "\(query.title) \(query.artist)")
        ]
        guard let smartURL = smartComponents?.url else { return ([], false) }

        let mids: [String]
        switch await requestData(url: smartURL, headers: qqHeaders) {
        case .unreachable: return ([], false)
        case .notFound: return ([], true)
        case .ok(let data):
            let parsed = decode(QQSmartboxResponse.self, from: data)
            mids = (parsed?.data?.song?.itemlist ?? []).compactMap(\.mid).filter { !$0.isEmpty }
        }

        guard !mids.isEmpty else { return ([], true) }

        var detailComponents = URLComponents(string: "https://c.y.qq.com/v8/fcg-bin/fcg_play_single_song.fcg")
        detailComponents?.queryItems = [
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "songmid", value: mids.prefix(10).joined(separator: ","))
        ]
        guard let detailURL = detailComponents?.url else { return ([], true) }

        switch await requestData(url: detailURL, headers: qqHeaders) {
        case .unreachable: return ([], false)
        case .notFound: return ([], true)
        case .ok(let data):
            let detail = decode(QQDetailResponse.self, from: data)
            return (detail?.data ?? [], true)
        }
    }

    static func fetchQQMusicLyrics(
        songmid: String,
        dropSynced: Bool = false,
        parseLRC: (String) -> [LyricsLine]
    ) async -> FetchResult {
        var components = URLComponents(string: "https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg")
        components?.queryItems = [
            URLQueryItem(name: "songmid", value: songmid),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "nobase64", value: "1")
        ]
        guard let url = components?.url else { return .noMatch }

        switch await requestData(url: url, headers: qqHeaders) {
        case .unreachable: return .unreachable
        case .notFound: return .noMatch
        case .ok(let data):
            guard let response = decode(QQLyricResponse.self, from: data),
                  let rawField = response.lyric, !rawField.isEmpty else {
                return .noMatch
            }
            let decodedText: String
            if !rawField.contains("["),
               let b64 = Data(base64Encoded: rawField),
               let utf8 = String(data: b64, encoding: .utf8) {
                decodedText = utf8
            } else {
                decodedText = rawField
            }
            guard let parsed = LyricsTextUtilities.parseAuto(decodedText, source: .qqMusic, parseLRC: parseLRC) else {
                return .noMatch
            }
            if dropSynced && !parsed.syncedLyrics.isEmpty {
                return .found(Lyrics(plainLyrics: parsed.plainLyrics, syncedLyrics: [], isInstrumental: parsed.isInstrumental, source: .qqMusic))
            }
            return .found(parsed)
        }
    }

    static func fetchQQMusic(
        query: LyricsLookupQuery,
        parseLRC: (String) -> [LyricsLine]
    ) async -> FetchResult {
        let (songs, reached) = await searchQQMusic(query: query)
        guard !songs.isEmpty else { return reached ? .noMatch : .unreachable }

        let ranked = songs.compactMap { song -> (song: QQSongDetail, score: Double, syncCompatible: Bool)? in
            let dur = song.interval ?? 0
            let score = LyricsMatchScorer.matchScore(
                candidateTitle: song.name,
                candidateArtist: song.artistName,
                candidateAlbum: song.album?.name,
                candidateDuration: dur,
                targetTitle: query.title,
                targetArtist: query.artist,
                targetAlbum: query.album,
                targetDuration: query.duration
            )
            guard score >= LyricsMatchScorer.minimumMatchScore else { return nil }
            let syncOk = LyricsMatchScorer.isSyncCompatible(dur, query.duration)
            let weighted = score + (syncOk ? 0.15 : 0)
            return (song, weighted, syncOk)
        }.sorted { $0.score > $1.score }

        var fallbackPlain: Lyrics?
        for item in ranked.prefix(3) {
            switch await fetchQQMusicLyrics(songmid: item.song.mid, dropSynced: !item.syncCompatible, parseLRC: parseLRC) {
            case .found(let lyrics):
                if !lyrics.syncedLyrics.isEmpty || lyrics.isInstrumental {
                    return .found(lyrics)
                }
                fallbackPlain = fallbackPlain ?? lyrics
            case .noMatch, .unreachable:
                continue
            }
        }

        if let fallbackPlain { return .found(fallbackPlain) }
        return .noMatch
    }

    // MARK: 6. KuGou

    private struct KuGouSearchResponse: Decodable {
        let candidates: [KuGouCandidate]?
    }

    struct KuGouCandidate: Decodable, Sendable {
        let id: String
        let accesskey: String
        let song: String?
        let singer: String?
        /// Duration in milliseconds.
        let duration: Double?

        var durationSeconds: Double {
            (duration ?? 0) / 1000.0
        }
    }

    private struct KuGouDownloadResponse: Decodable {
        let content: String?
    }

    static func searchKuGou(query: LyricsLookupQuery) async -> (candidates: [KuGouCandidate], reached: Bool) {
        var components = URLComponents(string: "https://krcs.kugou.com/search")
        var items = [
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "man", value: "yes"),
            URLQueryItem(name: "client", value: "mobi"),
            URLQueryItem(name: "keyword", value: "\(query.artist) - \(query.title)")
        ]
        if query.duration > 0 {
            items.append(URLQueryItem(name: "duration", value: String(Int((query.duration * 1000).rounded()))))
        }
        components?.queryItems = items
        guard let url = components?.url else { return ([], false) }

        switch await requestData(url: url) {
        case .unreachable: return ([], false)
        case .notFound: return ([], true)
        case .ok(let data):
            let response = decode(KuGouSearchResponse.self, from: data)
            return (response?.candidates ?? [], true)
        }
    }

    static func fetchKuGouLyrics(
        id: String,
        accesskey: String,
        dropSynced: Bool = false,
        parseLRC: (String) -> [LyricsLine]
    ) async -> FetchResult {
        var components = URLComponents(string: "https://lyrics.kugou.com/download")
        components?.queryItems = [
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "client", value: "pc"),
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "accesskey", value: accesskey),
            URLQueryItem(name: "fmt", value: "lrc"),
            URLQueryItem(name: "charset", value: "utf8")
        ]
        guard let url = components?.url else { return .noMatch }

        switch await requestData(url: url) {
        case .unreachable: return .unreachable
        case .notFound: return .noMatch
        case .ok(let data):
            guard let response = decode(KuGouDownloadResponse.self, from: data),
                  let encoded = response.content,
                  let decodedData = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters),
                  var text = String(data: decodedData, encoding: .utf8) else {
                return .noMatch
            }
            if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
            guard let parsed = LyricsTextUtilities.parseAuto(text, source: .kugou, parseLRC: parseLRC) else {
                return .noMatch
            }
            if dropSynced && !parsed.syncedLyrics.isEmpty {
                return .found(Lyrics(plainLyrics: parsed.plainLyrics, syncedLyrics: [], isInstrumental: parsed.isInstrumental, source: .kugou))
            }
            return .found(parsed)
        }
    }

    static func fetchKuGou(
        query: LyricsLookupQuery,
        parseLRC: (String) -> [LyricsLine]
    ) async -> FetchResult {
        let (candidates, reached) = await searchKuGou(query: query)
        guard !candidates.isEmpty else { return reached ? .noMatch : .unreachable }

        let ranked = candidates.compactMap { candidate -> (candidate: KuGouCandidate, score: Double, syncCompatible: Bool)? in
            let dur = candidate.durationSeconds
            let score = LyricsMatchScorer.matchScore(
                candidateTitle: candidate.song ?? "",
                candidateArtist: candidate.singer ?? "",
                candidateAlbum: nil,
                candidateDuration: dur,
                targetTitle: query.title,
                targetArtist: query.artist,
                targetAlbum: query.album,
                targetDuration: query.duration
            )
            guard score >= LyricsMatchScorer.minimumMatchScore else { return nil }
            let syncOk = LyricsMatchScorer.isSyncCompatible(dur, query.duration)
            let weighted = score + (syncOk ? 0.15 : 0)
            return (candidate, weighted, syncOk)
        }.sorted { $0.score > $1.score }

        var fallbackPlain: Lyrics?
        for item in ranked.prefix(3) {
            switch await fetchKuGouLyrics(
                id: item.candidate.id,
                accesskey: item.candidate.accesskey,
                dropSynced: !item.syncCompatible,
                parseLRC: parseLRC
            ) {
            case .found(let lyrics):
                if !lyrics.syncedLyrics.isEmpty || lyrics.isInstrumental {
                    return .found(lyrics)
                }
                fallbackPlain = fallbackPlain ?? lyrics
            case .noMatch, .unreachable:
                continue
            }
        }

        if let fallbackPlain { return .found(fallbackPlain) }
        return .noMatch
    }
}
