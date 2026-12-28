import Foundation

// MARK: - Stream parsing, ranking & smart auto-select
//
// Add-on streams carry almost everything in free-text name/title/
// description ("Movie.2024.2160p.UHD.BluRay.REMUX.DV.HDR.TrueHD.7.1
// 62.4 GB"). This parser extracts the signals Rakan cares about —
// quality, HDR flavour, remux, codec, audio, size, language hints —
// scores each stream against his ranking preferences, and powers the
// one-click تشغيل button plus sort/filter on the detail page.
// Nothing here assumes a particular add-on; unknown signals are neutral.

enum HDRKind: String, CaseIterable, Identifiable {
    case dolbyVision, hdr10Plus, hdr10, hlg, sdr, unknown
    var id: String { rawValue }
    var label: String {
        switch self {
        case .dolbyVision: return "Dolby Vision"
        case .hdr10Plus: return "HDR10+"
        case .hdr10: return "HDR10"
        case .hlg: return "HLG"
        case .sdr: return "SDR"
        case .unknown: return ""
        }
    }
    var isHDR: Bool {
        self == .dolbyVision || self == .hdr10Plus
            || self == .hdr10 || self == .hlg
    }
}

struct StreamInfo: Hashable {
    /// 4 = 2160p/4K, 3 = 1080p, 2 = 720p, 1 = 480p/SD, 0 = unknown.
    var qualityRank: Int = 0
    var qualityLabel: String = ""
    var hdr: HDRKind = .unknown
    var isRemux: Bool = false
    /// Source/quality type in English, exactly as shown on the
    /// stream card («الجودة: REMUX»): REMUX / BluRay / WEB-DL /
    /// WEBRip / HDTV / … Empty when the add-on didn't state it.
    var sourceLabel: String = ""
    var codecLabel: String = ""
    /// Primary audio (legacy single value: scoring, comparison
    /// table, server-memory signature).
    var audioLabel: String = ""
    /// Every audio format stated, English, in the order the
    /// add-on mentioned them («الصوت: Dolby Digital, DTS-HD MA»).
    var audioLabels: [String] = []
    /// Short audio badge for the card's top row (DTS-HD MA /
    /// Atmos / TrueHD / …); empty when no audio was stated.
    var audioBadgeLabel: String = ""
    /// Channel layout as stated («القنوات: 5.1»): 7.1 / 5.1 / 2.0.
    var audioChannels: String = ""
    /// Streaming platform stated by the add-on, English
    /// («المنصة: Movies Anywhere»); empty when not stated.
    var platformLabel: String = ""
    /// "Profile 7 FEL" / "Profile 8" / "Profile 5" hint.
    var dvProfileLabel: String = ""
    var sizeGB: Double? = nil
    var bitrateMbps: Double? = nil
    var languageHints: [String] = []
    /// Dialogue/audio languages stated by the add-on, as
    /// ISO-ish codes ("en", "hi", …) in mention order.
    /// Empty = not stated (the card shows «غير معروف»,
    /// never a guess).
    var audioLanguageCodes: [String] = []
    /// Embedded-subtitle languages stated by the add-on,
    /// Arabic first when present. Empty = not stated.
    var subtitleLanguageCodes: [String] = []
    /// A subtitle track is stated (subs/hardsub/مترجم/…)
    /// even when its language is not.
    var hasSubtitleHint: Bool = false
    /// The add-on explicitly states there are no subtitles
    /// ("no subs" / «بدون ترجمة») and states no positive
    /// subtitle signal beside it.
    var subtitlesExplicitlyNone: Bool = false
    var isMultiAudio: Bool = false
    var isDualAudio: Bool = false
    var isMultiSubtitles: Bool = false
    /// The add-on EXPLICITLY states original dialogue:
    /// "original audio/language", subbed/VOSTFR, undubbed,
    /// «الأصلية». This is the only signal that may put the
    /// «الأصلية» tag on the card when no dialogue language
    /// is stated — never inferred from absence, and English
    /// audio alone no longer counts (build 43: the work's
    /// real original_language decides, see languageTier).
    var hasOriginalLanguageHint: Bool = false
    /// Dubbed dialogue stated (dubbed/dub/مدبلج/Latino/VF…).
    var isDubbed: Bool = false
    /// Build 45: an explicit season-pack marker was stated
    /// ("complete season" / "season pack" / "S01 complete" /
    /// «الموسم كامل» …) with NO episode marker beside it
    /// (SxxExx / E01 / "episode N" — see StreamParser).
    /// The marker alone is not the verdict: whether it
    /// counts is `isSeasonPack(episodeRuntimeMinutes:)`,
    /// because a movie is never a season pack.
    var hasSeasonPackMarker: Bool = false

    var hasArabicSubtitles: Bool {
        subtitleLanguageCodes.contains("ar")
    }

    /// Rakan's language tier inside ONE quality tier
    /// (build 43). Quality always wins first (the score
    /// bands / sorted()); this only orders same-quality
    /// sources. Dialogue base, Arabic subtitles +1 on top
    /// (except Arabic-original, below):
    ///   4 = original dialogue: stated language matches
    ///       the work's TMDB original_language, explicit
    ///       original/subbed, or MULTI/dual (the original
    ///       track rides along);
    ///   2 = dialogue unstated — or, when the original
    ///       language is UNKNOWN (no TMDB token), any
    ///       stated language too: no token, no punishment
    ///       and no English stand-in privilege;
    ///   1 = stated OTHER language (original known, stated
    ///       dialogue is not it): below unstated at the
    ///       same subtitle status, so other+Arabic-subs
    ///       (2) still ties unstated-without-subs and
    ///       beats dubbed;
    ///   0 = dubbed with no original track stated.
    /// Arabic-original special case: stated Arabic audio
    /// is the original and needs no Arabic-subtitle bonus
    /// to top the tier (5 either way), and a bare stated
    /// «Arabic» (parsed as an Arabic subtitle code, no
    /// dialogue stated) counts as stated Arabic dialogue
    /// for an Arabic work, not merely a subtitle track.
    func languageTier(originalLanguage: String?) -> Int {
        let original = StreamLanguage.normalize(originalLanguage)
        let stated = audioLanguageCodes.compactMap {
            StreamLanguage.normalize($0)
        }
        let hasOriginalTrack = hasOriginalLanguageHint
            || isMultiAudio || isDualAudio
        // Dubbed with no original track stated is last,
        // whatever language the dub claims to be.
        if isDubbed, !hasOriginalTrack {
            return hasArabicSubtitles ? 1 : 0
        }
        if let original {
            if stated.contains(original) {
                // Arabic original: top with or without
                // Arabic subtitles (they add nothing).
                return original == "ar"
                    ? 5
                    : 4 + (hasArabicSubtitles ? 1 : 0)
            }
            if hasOriginalTrack {
                return 4 + (original != "ar"
                            && hasArabicSubtitles ? 1 : 0)
            }
            if original == "ar", stated.isEmpty,
               hasArabicSubtitles {
                return 5
            }
            if !stated.isEmpty {
                return 1 + (hasArabicSubtitles ? 1 : 0)
            }
            return 2 + (hasArabicSubtitles ? 1 : 0)
        }
        if hasOriginalTrack {
            return 4 + (hasArabicSubtitles ? 1 : 0)
        }
        return 2 + (hasArabicSubtitles ? 1 : 0)
    }

    /// Unknown-original tier (legacy callers/tests).
    var languageTier: Int {
        languageTier(originalLanguage: nil)
    }

    /// Build 44 source category — the FIRST ordering key,
    /// ahead of quality (Rakan never watches dubbed, so a
    /// dubbed source is last absolutely, whatever its
    /// quality; this overrides quality-always for the
    /// dubbed category only). Nothing is hidden: every
    /// source stays in the list, only the order changes.
    ///   0 = original-language dialogue with Arabic
    ///       subtitles (stated original match, explicit
    ///       original/subbed, or MULTI/dual carrying the
    ///       original track; an Arabic-original work needs
    ///       no Arabic-subtitle bonus to sit here);
    ///   1 = add-on sources: non-dubbed, no embedded
    ///       subtitles stated (subtitles come from the
    ///       subtitle add-ons during playback);
    ///   2 = embedded-subtitle sources, non-dubbed, that
    ///       did not qualify for category 0;
    ///   3 = dubbed, last regardless of quality. Explicit
    ///       dubbing counts, and so does stated dialogue
    ///       in another language WITHOUT a dubbing word —
    ///       but only when confirmed against the work's
    ///       real original_language: with the original
    ///       unknown, a stated language is never punished
    ///       as a dub. MULTI/dual/explicit-original with
    ///       the original track is never dubbed-last, even
    ///       beside a dubbing word.
    /// Within a category: quality, then languageTier.
    func sourceCategory(originalLanguage: String?) -> Int {
        let original = StreamLanguage.normalize(originalLanguage)
        let stated = audioLanguageCodes.compactMap {
            StreamLanguage.normalize($0)
        }
        let hasOriginalTrack = hasOriginalLanguageHint
            || isMultiAudio || isDualAudio
        let statedOriginal = original != nil
            && stated.contains(original!)
        // Dubbed last, absolutely (see above). An explicit
        // dubbing statement counts even when the dubbed
        // language happens to match the original.
        if isDubbed, !hasOriginalTrack { return 3 }
        if !hasOriginalTrack, !statedOriginal,
           original != nil, !stated.isEmpty {
            // Stated dialogue confirmed not to be the
            // original language: a dub in effect.
            return 3
        }
        // Category 0: original dialogue + Arabic subtitles.
        if statedOriginal || hasOriginalTrack {
            if original == "ar" { return 0 }
            if hasArabicSubtitles { return 0 }
        }
        if original == "ar", stated.isEmpty,
           hasArabicSubtitles, !isDubbed {
            // Bare stated «Arabic» on an Arabic work is
            // stated Arabic dialogue (see languageTier).
            return 0
        }
        // Embedded subtitles stated (a language list, a
        // bare subs/hardsub hint, or multi-subs) put a
        // non-dubbed source in category 2; no embedded
        // statement is the add-on-subtitle category 1.
        let embeddedStated = hasSubtitleHint
            || !subtitleLanguageCodes.isEmpty
            || isMultiSubtitles
        return embeddedStated ? 2 : 1
    }

    /// Build 45: is this source a whole-season pack rather
    /// than the requested episode? Rakan's rule: a pack
    /// is marked 🎁 beside its size and demoted to the
    /// very end (below even dubbed) — a real episode
    /// always has priority; nothing is hidden.
    ///
    /// `episodeRuntimeMinutes` is the episode context:
    /// nil means "not an episode" (a movie, or a caller
    /// that does not know) and NEVER counts as a pack.
    /// A non-nil value means an episode was requested
    /// (0 = its runtime is unknown; the value itself no
    /// longer decides anything).
    ///
    /// Build 50, item 6: the ONLY signal is an explicit
    /// pack statement in the link/name
    /// (`hasSeasonPackMarker`, parsed). Size NEVER
    /// counts, at any size and for any source type: the
    /// old implied-bitrate ceiling marked a genuine
    /// 108 GB REMUX episode 🎁 and demoted it, which is
    /// exactly the file Rakan wants first. An explicitly
    /// stated pack still demotes below episode files
    /// through the existing pack band / realFirst order.
    func isSeasonPack(episodeRuntimeMinutes: Int?) -> Bool {
        episodeRuntimeMinutes != nil && hasSeasonPackMarker
    }

    var isCachedHint: Bool = false
    /// ⌛/⏳ stated by the add-on (not cached yet) — the card's
    /// server line shows ⌛ instead of ⚡.
    var isUncachedHint: Bool = false
    /// CAM/TS/screener-style source (excludable in auto-select).
    var isLowQualitySource: Bool = false

    /// Short badges explaining the stream (and why smart-play picked it).
    var badges: [String] {
        var result: [String] = []
        if !qualityLabel.isEmpty { result.append(qualityLabel) }
        if !sourceLabel.isEmpty {
            result.append(sourceLabel)
        } else if isRemux {
            result.append("REMUX")
        }
        if hdr != .unknown { result.append(hdr.label) }
        if !codecLabel.isEmpty { result.append(codecLabel) }
        if !audioLabel.isEmpty { result.append(audioLabel) }
        if let sizeGB {
            result.append(String(format: "%.1f GB", sizeGB))
        }
        return result
    }
}

/// Languages a stream name/description can state, with the
/// whole tokens that state them (English name, release-tag
/// code, Arabic name). Conservative on purpose: ambiguous
/// short codes that are also words/names ("may", "ben",
/// "pan", "mal", "per") are omitted, so an unstated
/// language stays «غير معروف» instead of a false claim.
enum StreamLanguage {
    static let table:
        [(code: String, english: String, arabic: String,
          tokens: [String])] = [
        ("ar", "Arabic", "العربية",
         ["arabic", "ara", "عربي", "العربي", "عربية",
          "العربية", "بالعربية"]),
        ("en", "English", "الإنجليزية",
         ["english", "eng", "إنجليزي", "انجليزي",
          "الإنجليزية", "الانجليزية", "بالإنجليزية"]),
        ("hi", "Hindi", "الهندية",
         ["hindi", "hin", "الهندية", "هندي"]),
        ("ur", "Urdu", "الأردية", ["urdu", "urd", "الأردية"]),
        ("ta", "Tamil", "التاميلية", ["tamil", "tam"]),
        ("te", "Telugu", "التيلوغوية", ["telugu"]),
        ("ml", "Malayalam", "المالايالامية", ["malayalam"]),
        ("kn", "Kannada", "الكانادية", ["kannada"]),
        ("bn", "Bengali", "البنغالية", ["bengali", "bangla"]),
        ("pa", "Punjabi", "البنجابية", ["punjabi"]),
        ("ko", "Korean", "الكورية",
         ["korean", "kor", "kr", "الكورية", "كوري"]),
        ("ja", "Japanese", "اليابانية",
         ["japanese", "jpn", "jp", "اليابانية", "ياباني"]),
        ("zh", "Chinese", "الصينية",
         ["chinese", "mandarin", "cantonese", "zho", "chi",
          "cn", "chs", "cht", "zh-cn", "zh-tw", "zh-hans",
          "zh-hant", "الصينية", "صيني"]),
        ("es", "Spanish", "الإسبانية",
         ["spanish", "espanol", "español", "castellano",
          "spa", "الإسبانية", "إسباني"]),
        ("fr", "French", "الفرنسية",
         ["french", "francais", "français", "fra", "fre",
          "الفرنسية", "فرنسي"]),
        ("de", "German", "الألمانية",
         ["german", "deutsch", "deu", "ger", "الألمانية"]),
        ("it", "Italian", "الإيطالية",
         ["italian", "italiano", "ita", "الإيطالية"]),
        ("pt", "Portuguese", "البرتغالية",
         ["portuguese", "portugues", "português", "por",
          "pt-br", "البرتغالية"]),
        ("ru", "Russian", "الروسية",
         ["russian", "rus", "русский", "الروسية", "روسي"]),
        ("tr", "Turkish", "التركية",
         ["turkish", "turkce", "türkçe", "tur", "التركية",
          "تركي"]),
        ("fa", "Persian", "الفارسية",
         ["persian", "farsi", "fas", "الفارسية"]),
        ("nl", "Dutch", "الهولندية",
         ["dutch", "nederlands", "nld", "dut", "الهولندية"]),
        ("pl", "Polish", "البولندية", ["polish", "polski"]),
        ("he", "Hebrew", "العبرية",
         ["hebrew", "heb", "iw", "العبرية"]),
        ("th", "Thai", "التايلاندية", ["thai", "tha"]),
        ("vi", "Vietnamese", "الفيتنامية",
         ["vietnamese", "vie"]),
        ("uk", "Ukrainian", "الأوكرانية",
         ["ukrainian", "ukr", "الأوكرانية"]),
        ("el", "Greek", "اليونانية",
         ["greek", "gre", "اليونانية"]),
        ("id", "Indonesian", "الإندونيسية",
         ["indonesian", "bahasa", "ind", "الإندونيسية"]),
        ("sv", "Swedish", "السويدية", ["swedish", "swe"]),
        ("da", "Danish", "الدنماركية", ["danish"]),
        ("no", "Norwegian", "النرويجية", ["norwegian"]),
        ("fi", "Finnish", "الفنلندية", ["finnish"]),
        ("cs", "Czech", "التشيكية", ["czech", "ces", "cze"]),
        ("hu", "Hungarian", "المجرية", ["hungarian", "hun"]),
        ("ro", "Romanian", "الرومانية", ["romanian", "ron"]),
        ("bg", "Bulgarian", "البلغارية", ["bulgarian", "bul"]),
        ("hr", "Croatian", "الكرواتية", ["croatian", "hrv"]),
        ("sr", "Serbian", "الصربية", ["serbian", "srp"]),
    ]

    static let codeByToken: [String: String] = {
        var map: [String: String] = [:]
        for entry in table {
            for token in entry.tokens where map[token] == nil {
                map[token] = entry.code
            }
        }
        return map
    }()

    /// Canonical ISO-639-1 code for any spelling a source
    /// may state: TMDB original_language ("zh", "ko"),
    /// ISO-639-2/3 ("zho", "eng", "ara"), legacy/region
    /// variants ("cn"->zh, "jp"->ja, "kr"->ko, "iw"->he,
    /// "in"->id, "nb"/"nn"->no, "pt-br"->pt, "zh-hans"->zh,
    /// "es-419"->es, "en-us"->en), and full language names
    /// in English or Arabic ("Chinese", "الصينية",
    /// "Mandarin"). Nil for empty/unknown input — an
    /// unknown original language must stay unknown, never
    /// guessed, so stated languages are not punished.
    static func normalize(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var value = raw.trimmingCharacters(
            in: .whitespacesAndNewlines).lowercased()
        guard !value.isEmpty else { return nil }
        // Full names (either language) and table tokens.
        if let code = codeByToken[value] { return code }
        for entry in table
        where value == entry.english.lowercased()
            || value == entry.arabic {
            return entry.code
        }
        // Underscore/region/script suffixes: keep the
        // primary subtag ("zh_hans_cn" -> "zh").
        value = value.replacingOccurrences(of: "_", with: "-")
        let primary = value.split(separator: "-")
            .first.map(String.init) ?? value
        let aliases: [String: String] = [
            "cn": "zh", "chi": "zh", "zho": "zh",
            "chs": "zh", "cht": "zh", "hk": "zh", "tw": "zh",
            "jp": "ja", "jpn": "ja",
            "kr": "ko", "kor": "ko",
            "eng": "en", "ara": "ar", "hin": "hi",
            "urd": "ur", "tam": "ta", "tel": "te",
            "mal": "ml", "kan": "kn", "ben": "bn",
            "pan": "pa", "spa": "es", "fra": "fr",
            "fre": "fr", "deu": "de", "ger": "de",
            "ita": "it", "por": "pt", "rus": "ru",
            "tur": "tr", "fas": "fa", "per": "fa",
            "nld": "nl", "dut": "nl", "pol": "pl",
            "heb": "he", "iw": "he", "tha": "th",
            "vie": "vi", "ukr": "uk", "ell": "el",
            "gre": "el", "ind": "id", "in": "id",
            "swe": "sv", "dan": "da", "nor": "no",
            "nb": "no", "nn": "no", "fin": "fi",
            "ces": "cs", "cze": "cs", "hun": "hu",
            "ron": "ro", "rum": "ro", "bul": "bg",
            "hrv": "hr", "srp": "sr",
        ]
        if let code = aliases[primary] { return code }
        if table.contains(where: { $0.code == primary }) {
            return primary
        }
        // A plausible bare 2-letter code TMDB may return
        // for a language outside the table (e.g. "ms",
        // "tl"): keep it, so a stated match/other is
        // still judged against the real original.
        if primary.count == 2,
           primary.allSatisfy({ $0.isLetter }) {
            return primary
        }
        return nil
    }

    static func name(code: String, arabic: Bool) -> String {
        guard let entry = table.first(where: { $0.code == code })
        else { return code.uppercased() }
        return arabic ? entry.arabic : entry.english
    }
}

enum StreamParser {
    /// Token-based parsing. The old substring search produced
    /// false positives everywhere: "fel" inside Fellowship
    /// meant Dolby Vision Profile 7, "hdr" inside HDRip meant
    /// HDR10, "cached" inside "uncached" meant cached, "720"
    /// inside "720 MB" meant 720p, and any BluRay encode was
    /// labelled REMUX. Signals now have to appear as whole
    /// release-name tokens (or token phrases), in order.
    static func parse(_ stream: AddonStream) -> StreamInfo {
        // Cap each field: add-on descriptions can be kilobytes
        // of prose/file lists, and parse runs per stream per
        // render. Signals live in the release name / first
        // lines; 2000 chars per field is generous.
        let text = [stream.name, stream.title, stream.description]
            .compactMap { $0 }
            .map { String($0.prefix(2000)) }
            .joined(separator: " ")
        let tokens = tokenize(text)
        let tokenSet = Set(tokens)
        func has(_ phrases: [String]) -> Bool {
            phrases.contains { phrase in
                // Single-token phrases (the overwhelming
                // majority) are a set lookup, not a scan.
                if !phrase.contains(" ") {
                    return tokenSet.contains(phrase)
                }
                return containsPhrase(
                    tokens, phrase.split(separator: " ")
                        .map(String.init))
            }
        }
        var info = StreamInfo()

        // Quality: a bare number only counts when it is not a
        // size/runtime value ("720 MB", "1080 min" are not
        // resolutions); the p-suffixed forms always count.
        func bareResolution(_ value: String) -> Bool {
            for (index, token) in tokens.enumerated()
            where token == value {
                let next = index + 1 < tokens.count
                    ? tokens[index + 1] : ""
                if !["mb", "gb", "mib", "gib", "min", "mins",
                     "minutes", "kbps", "mbps"].contains(next) {
                    return true
                }
            }
            return false
        }
        if has(["2160p", "4k", "uhd", "فوركي", "فور كي"])
            || bareResolution("2160") {
            info.qualityRank = 4; info.qualityLabel = "4K"
        } else if has(["1080p", "fhd"]) || bareResolution("1080") {
            info.qualityRank = 3; info.qualityLabel = "1080p"
        } else if has(["720p"]) || bareResolution("720") {
            info.qualityRank = 2; info.qualityLabel = "720p"
        } else if has(["480p", "360p", "sd"])
            || bareResolution("480") {
            info.qualityRank = 1; info.qualityLabel = "SD"
        }

        // HDR flavour (order matters: DV > HDR10+ > HDR10 > HLG).
        // A bare "profile 7" is not Dolby Vision evidence (HEVC
        // profiles exist too) — DV needs its own token.
        if has(["dolby vision", "dolbyvision", "dovi", "dv",
                "دولبي فيجن", "دولبي فيجين"]) {
            info.hdr = .dolbyVision
        } else if has(["hdr10+", "hdr10plus", "hdr10 plus"]) {
            info.hdr = .hdr10Plus
        } else if has(["hdr10", "hdr"]) {
            info.hdr = .hdr10
        } else if has(["hlg"]) {
            info.hdr = .hlg
        } else if has(["sdr"]) {
            info.hdr = .sdr
        }

        // Dolby Vision profile hint, only alongside actual DV
        // evidence ("fel" as a whole token, never Fellowship).
        if info.hdr == .dolbyVision {
            if has(["profile 7", "p7", "fel"]) {
                info.dvProfileLabel = "Profile 7 FEL"
            } else if has(["profile 8", "p8"]) {
                info.dvProfileLabel = "Profile 8"
            } else if has(["profile 5", "p5"]) {
                info.dvProfileLabel = "Profile 5"
            }
        }

        // REMUX means remux: a BluRay encode is not a remux
        // (this also gates the only-4K-remux auto filter).
        info.isRemux = has(["remux", "bdremux", "ريموكس"])

        // Source/quality type for the card («الجودة: …»),
        // English even in the Arabic UI. REMUX wins over the
        // BluRay it was ripped from, as on the reference card.
        if info.isRemux {
            info.sourceLabel = "REMUX"
        } else if has(["web-dl", "web dl", "webdl"]) {
            info.sourceLabel = "WEB-DL"
        } else if has(["webrip", "web-rip", "web rip"]) {
            info.sourceLabel = "WEBRip"
        } else if has(["bluray", "blu-ray", "blu ray", "uhd bd",
                       "bdrip", "brrip"]) {
            // BRRip/BDRip are BluRay encodes; keep their own
            // label below when stated, so check them first.
            if has(["brrip"]) {
                info.sourceLabel = "BRRip"
            } else if has(["bdrip"]) {
                info.sourceLabel = "BDRip"
            } else {
                info.sourceLabel = "BluRay"
            }
        } else if has(["hdtv"]) {
            info.sourceLabel = "HDTV"
        } else if has(["dvdrip"]) {
            info.sourceLabel = "DVDRip"
        } else if has(["hdrip"]) {
            info.sourceLabel = "HDRip"
        }

        // Video codec (whole tokens: "avc"/"av1" inside a hash
        // or a title word no longer counts).
        if has(["hevc", "h265", "h 265", "x265",
                "إتش إي في سي", "اتش اي في سي", "هيفيك"]) {
            info.codecLabel = "HEVC"
        } else if has(["av1"]) {
            info.codecLabel = "AV1"
        } else if has(["h264", "h 264", "x264", "avc"]) {
            info.codecLabel = "H.264"
        }

        // Audio: every format stated, English, in mention
        // order («الصوت: Dolby Digital, DTS-HD MA»); the card
        // badge is the strongest one. Arabic transliterations
        // included for add-ons that format descriptions in
        // Arabic («دولبي أتموس»).
        let audioFormats: [(label: String, needles: [String])] = [
            ("DTS-HD MA", ["dts-hd ma", "dts hd ma",
                           "dts-hd master", "dts hd master",
                           "dtshd ma", "dts-ma", "dts ma",
                           "ماستر أوديو", "ماستر اوديو"]),
            ("DTS:X", ["dts:x", "dts x", "dtsx"]),
            ("DTS-HD", ["dts-hd", "dts hd", "dtshd"]),
            ("TrueHD", ["truehd", "true hd"]),
            ("Atmos", ["atmos", "أتموس", "اتموس"]),
            ("E-AC-3", ["eac3", "e-ac-3", "ddp", "ddp5", "dd+",
                        "dd+5",
                        "dolby digital plus",
                        "دولبي ديجيتال بلس"]),
            ("Dolby Digital", ["dolby digital",
                               "دولبي ديجيتال", "ac3", "ac-3",
                               "dd5"]),
            ("DTS", ["dts", "دي تي إس"]),
            ("AAC", ["aac"]),
            ("FLAC", ["flac"]),
            ("Opus", ["opus"]),
        ]
        var firstIndexByToken: [String: Int] = [:]
        for (index, token) in tokens.enumerated()
        where firstIndexByToken[token] == nil {
            firstIndexByToken[token] = index
        }
        var foundAudio: [(label: String, position: Int)] = []
        for format in audioFormats {
            // A plainer format never duplicates a richer one
            // already found (DTS inside DTS-HD MA, Dolby
            // Digital inside Dolby Digital Plus).
            if format.label == "DTS",
               foundAudio.contains(where: {
                   $0.label.hasPrefix("DTS") }) { continue }
            if format.label == "DTS-HD",
               foundAudio.contains(where: {
                   $0.label == "DTS-HD MA" }) { continue }
            if format.label == "Dolby Digital",
               foundAudio.contains(where: {
                   $0.label == "E-AC-3" }) { continue }
            let positions = format.needles.compactMap { needle in
                needle.contains(" ")
                    ? phraseIndex(tokens, needle.split(
                        separator: " ").map(String.init))
                    : firstIndexByToken[needle]
            }
            if let position = positions.min() {
                foundAudio.append((format.label, position))
            }
        }
        // Atmos rides on TrueHD or E-AC-3: one combined label,
        // not the carrier listed beside it («الصوت: Dolby Atmos»).
        let hasAtmos = foundAudio.contains { $0.label == "Atmos" }
        if hasAtmos,
           let trueHD = foundAudio.firstIndex(
               where: { $0.label == "TrueHD" }) {
            foundAudio[trueHD].label = "TrueHD Atmos"
            foundAudio.removeAll { $0.label == "Atmos" }
        } else if hasAtmos {
            if let atmos = foundAudio.firstIndex(
                where: { $0.label == "Atmos" }) {
                foundAudio[atmos].label = "Dolby Atmos"
            }
            foundAudio.removeAll { $0.label == "E-AC-3" }
        }
        info.audioLabels = foundAudio
            .sorted { $0.position < $1.position }
            .map(\.label)
        // Badge/primary priority, strongest first.
        let badgePriority = ["DTS-HD MA", "DTS:X", "TrueHD Atmos",
                             "TrueHD", "Dolby Atmos", "DTS-HD",
                             "E-AC-3", "Dolby Digital", "DTS",
                             "AAC", "FLAC", "Opus"]
        let primary = badgePriority.first {
            info.audioLabels.contains($0)
        } ?? ""
        info.audioBadgeLabel = primary == "Dolby Atmos"
            || primary == "TrueHD Atmos" ? "Atmos" : primary
        // Legacy single value (scoring/comparison/signature)
        // keeps its old spellings where they existed.
        info.audioLabel = primary == "Dolby Digital" ? "AC-3"
            : primary == "Dolby Atmos" ? "Atmos" : primary
        info.audioChannels = parseChannels(text)
        info.platformLabel = parsePlatform(text: text,
                                           tokens: tokens)

        info.sizeGB = parseSizeGB(text)
        info.bitrateMbps = parseBitrateMbps(text)
        // "uncached" must win over the "cached" inside it.
        info.isUncachedHint = has(["uncached", "not cached"])
            || text.contains("⌛") || text.contains("⏳")
        // "instant" alone is marketing prose ("instant
        // streaming"), not a cache state.
        info.isCachedHint = !info.isUncachedHint
            && (has(["cached"]) || text.contains("⚡"))
        // Bare "cam" is a title word as often as a source
        // (the film "Cam"); camrip/hdcam carry the signal.
        info.isLowQualitySource = has([
            "hdcam", "camrip", "hdts", "telesync",
            "screener", "dvdscr", "workprint"])
            // A bare "ts" token only counts with no stated
            // resolution beside it (initials/title words).
            || (has(["ts"]) && info.qualityRank == 0)

        // Dialogue/subtitle languages (context-aware: an
        // "ENG" tag is audio, "Arabic Subs" is a subtitle
        // track, "Subtitles: English, Arabic" is a list).
        // Bare "ar"/"en" are aspect-ratio / initials tokens
        // in release names, not language evidence; "ar"
        // counts only beside a subtitle marker ("AR Subs").
        let languages = parseLanguages(fields: [
            stream.name, stream.title, stream.description
        ].compactMap { $0 }.map { String($0.prefix(2000)) })
        info.audioLanguageCodes = languages.audioCodes
        info.subtitleLanguageCodes = languages.subtitleCodes
        info.hasSubtitleHint = languages.hasSubtitleHint
        info.subtitlesExplicitlyNone =
            languages.subtitlesExplicitlyNone
            && !languages.hasSubtitleHint
            && languages.subtitleCodes.isEmpty
        info.isMultiAudio = languages.isMultiAudio
        info.isDualAudio = languages.isDualAudio
        info.isMultiSubtitles = languages.isMultiSubtitles
        info.hasOriginalLanguageHint =
            languages.hasOriginalLanguageHint
        info.isDubbed = languages.isDubbed
        // Legacy hints (preferred-language scoring, the
        // comparison table's «عربي مذكور» cell).
        if languages.audioCodes.contains("ar")
            || languages.subtitleCodes.contains("ar") {
            info.languageHints.append("ar")
        }
        if languages.audioCodes.contains("en")
            || languages.subtitleCodes.contains("en") {
            info.languageHints.append("en")
        }
        if languages.isMultiAudio || languages.isDualAudio {
            info.languageHints.append("multi")
        }

        // Season-pack marker (build 45; build 50 item 6:
        // this explicit statement is now the ONLY pack
        // signal — size never counts): an explicit pack
        // statement ("complete season" / "season pack" /
        // "full season" / "entire season" / "S01 complete"
        // / "S01 pack" / «الموسم كامل») with NO episode
        // marker beside it (SxxExx, E01, "episode N", 1x05,
        // «الحلقة»): a stream that names its episode is a
        // real episode however it is packaged. Checked in
        // the name/title/description AND in the link's
        // filename (the last URL path component only, so
        // an opaque debrid hash or a host/path word can
        // never state a pack). Token checks, not
        // substrings, so "Packard" or a title word never
        // counts.
        func isDigits(_ value: Substring) -> Bool {
            !value.isEmpty && value.allSatisfy(\.isNumber)
        }
        // "s01" / "s1" season token (not "s01e05").
        func isSeasonToken(_ token: String) -> Bool {
            token.hasPrefix("s") && token.count <= 3
                && isDigits(token.dropFirst())
        }
        func hasEpisodeMarker(_ token: String) -> Bool {
            // SxxExx (incl. ranges: s01e01e02 / s01e01-02).
            if token.hasPrefix("s"),
               let eIndex = token.dropFirst()
                   .firstIndex(of: "e") {
                let season = token[token.index(
                    after: token.startIndex)..<eIndex]
                let rest = token[token.index(
                    after: eIndex)...]
                if isDigits(season), season.count <= 2,
                   let first = rest.first, first.isNumber {
                    return true
                }
            }
            // 1x05 form.
            if let xIndex = token.firstIndex(of: "x") {
                let before = token[..<xIndex]
                let after = token[token.index(
                    after: xIndex)...]
                if isDigits(before), before.count <= 2,
                   isDigits(after), after.count <= 3 {
                    return true
                }
            }
            // Bare E01 / EP01 episode token.
            if token.hasPrefix("ep"),
               isDigits(token.dropFirst(2)),
               token.count <= 5 {
                return true
            }
            if token.hasPrefix("e"),
               isDigits(token.dropFirst()),
               token.count <= 4 {
                return true
            }
            return false
        }
        func explicitPackMarker(
            in tokens: [String]) -> Bool {
            var episodeStated = tokens.contains {
                hasEpisodeMarker($0) || $0 == "الحلقة"
            }
            if !episodeStated {
                // "episode 5" / "ep 5" phrase form.
                for (index, token) in tokens.enumerated()
                where token == "episode" || token == "ep" {
                    let next = index + 1 < tokens.count
                        ? tokens[index + 1] : ""
                    if isDigits(Substring(next)) {
                        episodeStated = true
                        break
                    }
                }
            }
            var packStated = [
                "complete season", "season pack", "full season",
                "entire season", "season complete",
                "complete series", "full series",
                "entire series", "seasonpack",
                "الموسم كامل", "الموسم الكامل", "كامل الموسم",
                "حزمة الموسم", "المسلسل كامل",
            ].contains { phrase in
                phrase.contains(" ")
                    ? containsPhrase(
                        tokens,
                        phrase.split(separator: " ")
                            .map(String.init))
                    : tokens.contains(phrase)
            }
            if !packStated {
                // "S01 complete" / "S01 pack" / "complete S01" /
                // "season 1 complete" / "S01PACK" forms.
                let packWords = ["complete", "pack", "full"]
                for (index, token) in tokens.enumerated() {
                    if token.hasPrefix("s"),
                       token.hasSuffix("pack"),
                       isDigits(token.dropFirst()
                           .dropLast(4)) {
                        packStated = true
                        break
                    }
                    let next = index + 1 < tokens.count
                        ? tokens[index + 1] : ""
                    if isSeasonToken(token),
                       packWords.contains(next) {
                        packStated = true
                        break
                    }
                    if packWords.contains(token),
                       isSeasonToken(next) {
                        packStated = true
                        break
                    }
                    if token == "season",
                       isDigits(Substring(next)) {
                        let after = index + 2 < tokens.count
                            ? tokens[index + 2] : ""
                        if packWords.contains(after) {
                            packStated = true
                            break
                        }
                    }
                }
            }
            return packStated && !episodeStated
        }
        // Link filename: last path component, query and
        // fragment stripped, percent-decoding applied so
        // "S01%20Complete%20Season.mkv" reads as stated.
        // The whole URL is NOT parsed: hashes/hosts must
        // not leak tokens into any other signal either.
        var linkTokens: [String] = []
        if let url = stream.url, !url.isEmpty {
            let path = url.split(separator: "?",
                                 maxSplits: 1).first
                .map(String.init) ?? url
            let filename = path.split(separator: "/")
                .last.map(String.init) ?? ""
            linkTokens = tokenize(
                filename.removingPercentEncoding
                    ?? filename)
        }
        info.hasSeasonPackMarker =
            explicitPackMarker(in: tokens)
            || explicitPackMarker(in: linkTokens)
        return info
    }

    private struct LanguageSignals {
        var audioCodes: [String] = []
        var subtitleCodes: [String] = []
        var hasSubtitleHint = false
        var subtitlesExplicitlyNone = false
        var isMultiAudio = false
        var isDualAudio = false
        var isMultiSubtitles = false
        var hasOriginalLanguageHint = false
        var isDubbed = false
    }

    /// Which stated languages are dialogue and which are
    /// subtitle tracks. Per clause (line / |-separated
    /// segment) a small state machine: an audio/subtitle
    /// marker colours the language list after it
    /// ("Subtitles: English, Arabic"), a marker right
    /// after a language colours that language ("Arabic
    /// Subs", "Hindi Dubbed"), and a bare mention falls
    /// back to release-name convention (a language tag is
    /// dialogue; a bare Arabic mention is the Arabic
    /// subtitle availability these add-ons state).
    /// Negations ("no subs", «بدون ترجمة», "not dubbed")
    /// never count as the thing they negate. Nothing
    /// stated = empty codes = «غير معروف» on the card.
    private static func parseLanguages(fields: [String])
        -> LanguageSignals {
        var signals = LanguageSignals()
        var explicitOriginal = false
        let audioMarkers: Set<String> = [
            "audio", "dubbed", "dub", "dublado", "dublaj",
            "صوت", "الصوت", "الحوار", "مدبلج", "مدبلجة",
            "دبلجة", "دوبلاج",
        ]
        let subtitleMarkers: Set<String> = [
            "sub", "subs", "subtitle", "subtitles",
            "subtitled", "hardsub", "hardsubs", "softsub",
            "softsubs", "hardcoded", "ترجمة", "الترجمة",
        ]
        let dubMarkers: Set<String> = [
            "dubbed", "dub", "dublado", "dublaj", "مدبلج",
            "مدبلجة", "دبلجة", "دوبلاج",
        ]
        let negations: Set<String> = [
            "no", "not", "without", "بدون", "لا", "ليس", "غير",
            "ليست",
        ]
        func addAudio(_ code: String) {
            if !signals.audioCodes.contains(code) {
                signals.audioCodes.append(code)
            }
        }
        func addSubtitle(_ code: String) {
            signals.hasSubtitleHint = true
            if !signals.subtitleCodes.contains(code) {
                signals.subtitleCodes.append(code)
            }
        }

        for field in fields {
            let clauses = field.split(whereSeparator: {
                $0.isNewline || $0 == "|" || $0 == "•"
                    || $0 == "·" || $0 == ";" || $0 == "—"
            })
            for clause in clauses {
                // Hyphen/colon compounds state both halves
                // ("arabic-subs", "dual-audio",
                // "audio:english"); a compound that is
                // itself a language token ("pt-br") stays
                // whole.
                let tokens = tokenize(String(clause))
                    .flatMap { token -> [String] in
                        if StreamLanguage.codeByToken[token]
                            != nil {
                            return [token]
                        }
                        return token.split(
                            whereSeparator: {
                                $0 == "-" || $0 == ":"
                            }).map(String.init)
                    }
                // "audio" / "subtitle" list state, and how
                // many tokens since its marker (a state
                // never colours a whole description).
                var state: String? = nil
                var stateAge = 100
                var lastLanguageNegated = false
                for (index, token) in tokens.enumerated() {
                    stateAge += 1
                    if stateAge > 16 { state = nil }
                    let previous = index > 0
                        ? tokens[index - 1] : ""
                    let beforePrevious = index > 1
                        ? tokens[index - 2] : ""
                    let next = index + 1 < tokens.count
                        ? tokens[index + 1] : ""
                    let negated = negations.contains(previous)
                        || (negations.contains(beforePrevious)
                            && ["توجد", "يوجد"].contains(previous))

                    // مترجم alone is the Arabic subtitle
                    // statement («فيلم مترجم»).
                    if token == "مترجم" || token == "مترجمة" {
                        if !negated { addSubtitle("ar") }
                        state = "subtitle"; stateAge = 0
                        continue
                    }
                    // Subbed / VOSTFR: original dialogue
                    // with subtitles (French for VOSTFR).
                    if token == "subbed" {
                        if !negated {
                            signals.hasSubtitleHint = true
                            explicitOriginal = true
                        }
                        state = "subtitle"; stateAge = 0
                        continue
                    }
                    if token == "vostfr" {
                        addSubtitle("fr")
                        explicitOriginal = true
                        continue
                    }
                    // Latino / VF are dubbed-dialogue tags.
                    if token == "latino" {
                        addAudio("es")
                        signals.isDubbed = true
                        continue
                    }
                    if token == "vf" || token == "vff" {
                        addAudio("fr")
                        signals.isDubbed = true
                        continue
                    }
                    if token == "undubbed" {
                        explicitOriginal = true
                        continue
                    }
                    if token == "multi" || token == "dual" {
                        if subtitleMarkers.contains(next) {
                            signals.isMultiSubtitles = true
                            signals.hasSubtitleHint = true
                        } else if token == "multi" {
                            signals.isMultiAudio = true
                        } else {
                            signals.isDualAudio = true
                        }
                        continue
                    }
                    if token == "original",
                       (["audio", "language", "version",
                         "soundtrack"].contains(next)
                        || ["audio", "language"]
                            .contains(previous)) {
                        explicitOriginal = true
                        continue
                    }
                    if token == "الأصلية" || token == "الاصلية" {
                        explicitOriginal = true
                        continue
                    }
                    // A marker after its language
                    // ("Arabic Subs ENG", "Hindi Dubbed")
                    // has already named its track; only a
                    // marker before a list ("Subtitles:
                    // Arabic, English") colours what
                    // follows, or the ENG after "Arabic
                    // Subs" would read as a subtitle.
                    let previousIsLanguage =
                        StreamLanguage.codeByToken[previous]
                            != nil || previous == "ar"
                    if audioMarkers.contains(token) {
                        if dubMarkers.contains(token), !negated {
                            signals.isDubbed = true
                        }
                        state = previousIsLanguage
                            ? nil : "audio"
                        stateAge = 0
                        continue
                    }
                    if subtitleMarkers.contains(token) {
                        if negated {
                            // "no subs" / «بدون ترجمة عربية»:
                            // a stated absence, not a track;
                            // the negated state also swallows
                            // a language named right after it.
                            signals.subtitlesExplicitlyNone = true
                            state = "none"; stateAge = 0
                        } else if lastLanguageNegated,
                                  ["sub", "subs", "subtitle",
                                   "subtitles"].contains(token) {
                            // "no Arabic subs" negates the
                            // Arabic track only; whether
                            // other subtitles exist is
                            // unstated, so claim nothing.
                            state = nil
                        } else {
                            signals.hasSubtitleHint = true
                            state = previousIsLanguage
                                ? nil : "subtitle"
                            stateAge = 0
                        }
                        lastLanguageNegated = false
                        continue
                    }
                    // "AR Subs": bare "ar" counts only
                    // directly beside a subtitle marker.
                    if token == "ar",
                       subtitleMarkers.contains(next)
                        || subtitleMarkers.contains(previous) {
                        if !negated, state != "none" {
                            addSubtitle("ar")
                        }
                        lastLanguageNegated = negated
                        continue
                    }
                    guard let code =
                        StreamLanguage.codeByToken[token]
                    else { continue }
                    if negated {
                        lastLanguageNegated = true
                        continue
                    }
                    // Inside a negated subtitle statement
                    // («بدون ترجمة عربية») a bare language
                    // is part of the negation, unless its
                    // own marker says otherwise.
                    if state == "none",
                       !subtitleMarkers.contains(next),
                       !audioMarkers.contains(next) {
                        continue
                    }
                    lastLanguageNegated = false
                    if subtitleMarkers.contains(next)
                        || next == "subbed"
                        || next == "مترجم" || next == "مترجمة" {
                        addSubtitle(code)
                    } else if audioMarkers.contains(next) {
                        addAudio(code)
                    } else if state == "subtitle" {
                        addSubtitle(code)
                    } else if state == "audio" {
                        addAudio(code)
                    } else if code == "ar" {
                        addSubtitle(code)
                    } else {
                        addAudio(code)
                    }
                }
            }
        }
        // Arabic first on the card, mention order otherwise.
        if let arabic = signals.subtitleCodes
            .firstIndex(of: "ar"), arabic > 0 {
            signals.subtitleCodes.remove(at: arabic)
            signals.subtitleCodes.insert("ar", at: 0)
        }
        // Explicit statement only (build 43): MULTI/dual
        // and a language matching the work's
        // original_language are judged in languageTier,
        // where the original is known; English audio is
        // not assumed original any more.
        signals.hasOriginalLanguageHint = explicitOriginal
        return signals
    }

    /// Release-name tokens: lowercased, split on anything that
    /// is not a letter/digit, keeping `-`, `+` and `:` inside a
    /// token so web-dl / hdr10+ / dts:x / e-ac-3 stay whole.
    /// Arabic words tokenize the same way.
    static func tokenize(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        func flush() {
            let token = current.trimmingCharacters(
                in: CharacterSet(charactersIn: "-+:"))
            if !token.isEmpty { tokens.append(token) }
            current = ""
        }
        for scalar in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar)
                || scalar == "-" || scalar == "+"
                || scalar == ":" {
                current.unicodeScalars.append(scalar)
            } else {
                flush()
            }
        }
        flush()
        return tokens
    }

    private static func phraseIndex(_ tokens: [String],
                                    _ phrase: [String]) -> Int? {
        guard !phrase.isEmpty, phrase.count <= tokens.count
        else { return nil }
        for start in 0...(tokens.count - phrase.count)
        where tokens[start] == phrase[0] {
            var matched = true
            for offset in 1..<phrase.count
            where tokens[start + offset] != phrase[offset] {
                matched = false
                break
            }
            if matched { return start }
        }
        return nil
    }

    private static func containsPhrase(_ tokens: [String],
                                       _ phrase: [String]) -> Bool {
        phraseIndex(tokens, phrase) != nil
    }

    /// Channel layout («القنوات: 5.1») from the raw text —
    /// tokens lose the dot. A rating ("5.1/10"), a size
    /// ("5.1 GB") or a version is not a channel layout;
    /// "DD5.1" (no separator) still counts.
    // Regexes compiled once: parse() runs per stream, and
    // recompiling three patterns each time dominated it.
    nonisolated(unsafe) private static let channelsRegex =
        try? NSRegularExpression(
            pattern: #"(?<![0-9.])(7\.1|5\.1|2\.1|2\.0|1\.0)(?![0-9./])(?!\s*(?:GB|MB|GiB|MiB|%))"#,
            options: [.caseInsensitive])
    nonisolated(unsafe) private static let sizeRegex =
        try? NSRegularExpression(
            pattern: #"(\d+(?:[.,]\d+)?)\s*(GiB|GB|MiB|MB|قيقا|غيغا|جيجا|ميغا)(?![A-Za-z])"#,
            options: [.caseInsensitive])
    nonisolated(unsafe) private static let bitrateRegex =
        try? NSRegularExpression(
            pattern: #"(\d+(?:[.,]\d+)?)\s*(Mbps|Mb/s|Mbit)"#,
            options: [.caseInsensitive])

    private static func parseChannels(_ text: String) -> String {
        guard let regex = channelsRegex,
              let match = regex.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text)
        else { return "" }
        return String(text[range])
    }

    /// Platform stated by the add-on («المنصة: Movies Anywhere»),
    /// English. Explicit names first, then the release-name
    /// source tags (NF / AMZN / DSNP / ATVP / MA …); a bare
    /// "MA" only counts once DTS-HD MA is excluded — i.e. an
    /// "ma" token not immediately preceded by a DTS token.
    private static func parsePlatform(text: String,
                                      tokens: [String]) -> String {
        // «المنصة: Movies Anywhere» — take the Latin words the
        // add-on itself wrote after the Arabic label.
        if let label = text.range(of: "المنصة:") {
            let rest = text[label.upperBound...]
            var words: [String] = []
            for word in rest.split(
                whereSeparator: { $0.isWhitespace }).prefix(3) {
                // Latin platform words only; stop at the next
                // Arabic label/line.
                guard word.allSatisfy({
                    $0.isASCII && ($0.isLetter || $0 == "+"
                                   || $0 == "&")
                }) else { break }
                words.append(String(word))
            }
            if !words.isEmpty {
                return words.joined(separator: " ")
            }
        }
        func has(_ phrases: [String]) -> Bool {
            phrases.contains {
                containsPhrase(tokens, $0.split(separator: " ")
                    .map(String.init))
            }
        }
        let platforms: [(label: String, needles: [String])] = [
            ("Movies Anywhere", ["movies anywhere"]),
            ("Netflix", ["netflix", "nf"]),
            ("Disney+", ["disney+", "disney plus", "dsnp"]),
            ("Apple TV+", ["apple tv+", "apple tv plus", "atvp"]),
            // Bare "amazon" is prose ("available on Amazon")
            // as often as a source tag; amzn is the tag.
            ("Prime Video", ["prime video", "amzn"]),
            ("Max", ["hbo max", "hmax"]),
            ("Hulu", ["hulu"]),
            ("Paramount+", ["paramount+", "paramount plus",
                            "pmtp"]),
            ("Peacock", ["peacock", "pcok"]),
            ("iTunes", ["itunes"]),
        ]
        for platform in platforms where has(platform.needles) {
            return platform.label
        }
        for (index, token) in tokens.enumerated() where token == "ma" {
            let previous = index > 0 ? tokens[index - 1] : ""
            // "MA" is the Movies Anywhere source tag only in
            // release-tag position (MA.WEB-DL / MA.WEBRip);
            // elsewhere it is a word/initials, and after DTS
            // it is DTS-HD MA audio.
            let next = index + 1 < tokens.count
                ? tokens[index + 1] : ""
            if !previous.hasPrefix("dts"),
               ["web-dl", "webdl", "webrip", "web-rip"]
                   .contains(next) {
                return "Movies Anywhere"
            }
        }
        return ""
    }

    private static func parseSizeGB(_ text: String) -> Double? {
        // "62.4 GB", "62,4GB", "850 MB", "1.2 GiB", "71.2 قيقا".
        // The unit must end the token: "25 Mbps" is a bitrate,
        // not 25 MB. When several sizes are stated (sample +
        // main file), the largest is the stream's size.
        guard let regex = sizeRegex else { return nil }
        var best: Double?
        for match in regex.matches(
            in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let valueRange = Range(match.range(at: 1),
                                         in: text),
                  let unitRange = Range(match.range(at: 2),
                                        in: text),
                  let value = Double(text[valueRange]
                    .replacingOccurrences(of: ",", with: "."))
            else { continue }
            let unit = text[unitRange].lowercased()
            let gb = unit.hasPrefix("m") || unit.hasPrefix("مي")
                ? value / 1024 : value
            // A single stream file past ~250 GB is a storage/
            // bundle figure in prose, not this stream's size.
            if gb > 0, gb < 250 {
                best = max(best ?? 0, gb)
            }
        }
        return best
    }

    private static func parseBitrateMbps(_ text: String) -> Double? {
        guard let regex = bitrateRegex,
              let match = regex.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)),
              let valueRange = Range(match.range(at: 1), in: text),
              let value = Double(text[valueRange]
                .replacingOccurrences(of: ",", with: "."))
        else { return nil }
        // Past ~200 Mbps it is a connection-speed figure in
        // prose, not a stream bitrate.
        return value > 0 && value < 200 ? value : nil
    }
}

/// One stream plus its parsed info and smart score.
struct RankedStream: Identifiable {
    /// Add-on identity (its manifest URL — `InstalledAddon.id`),
    /// NOT the display name: two installed add-ons can share a
    /// name (e.g. two AIOStreams configs), and grouping/identity
    /// by name merged their streams into one group and collided
    /// row IDs. `addonName` remains for display/server memory.
    var addonID: String
    var addonName: String
    var stream: AddonStream
    var info: StreamInfo
    var score: Double
    /// Server-memory signature, precomputed once at rank time
    /// (the detail page compares it on every render).
    var signature: String = ""
    var id: String { addonID + "|" + stream.id }
}

enum StreamRanker {
    /// Parsed-info cache (round 10 perf): sources arrive
    /// add-on by add-on and the detail page re-ranks on
    /// every arrival — that used to re-parse EVERY stream
    /// (tokenize + regexes over name/title/description) on
    /// the main thread each time. Parsing is a pure
    /// function of those three fields, so it is cached by
    /// their FNV-1a hash + length; only newly arrived
    /// streams parse. Scoring still runs per rank (cheap,
    /// settings-dependent). Bounded: cleared wholesale at
    /// the cap (a title's sources fit far below it).
    private static let parseCacheLock = NSLock()
    nonisolated(unsafe) private static var parseCache:
        [String: StreamInfo] = [:]
    private static let parseCacheLimit = 4_000

    static func parsedInfo(for stream: AddonStream)
        -> StreamInfo {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        var length = 0
        for field in [stream.name, stream.title,
                      stream.description] {
            // Field separator so ("ab","c") != ("a","bc").
            hash ^= 0xff
            hash &*= 0x0000_0100_0000_01b3
            guard let field else { continue }
            // Same 2000-char cap the parser applies.
            for byte in field.prefix(2000).utf8 {
                hash ^= UInt64(byte)
                hash &*= 0x0000_0100_0000_01b3
                length += 1
            }
        }
        let key = "\(hash)|\(length)"
        if let cached = parseCacheLock.withLock({
            parseCache[key]
        }) {
            return cached
        }
        let info = StreamParser.parse(stream)
        parseCacheLock.withLock {
            if parseCache.count >= parseCacheLimit {
                parseCache.removeAll()
            }
            parseCache[key] = info
        }
        return info
    }

    /// Playable now, or resolvable via the configured Debrid
    /// provider (auto picks additionally require debridAutoResolve;
    /// a manual tap may always resolve — see DetailView).
    static func isAutoCandidate(stream: AddonStream,
                                settings: CustomizationSettings)
        -> Bool {
        stream.isPlayable
            || (stream.isDebridResolvable
                && settings.debridProvider != .none
                && settings.debridAutoResolve)
    }

    /// Scores a stream against the user's ranking preferences.
    /// Higher is better. Streams that can neither play nor be
    /// Debrid-resolved score -infinity.
    ///
    /// Rakan's ranking rule is lexicographic, encoded as
    /// bands so no preference bonus can cross them:
    /// source category first (build 44 — original+Arabic
    /// subs, then add-on sources, then embedded-subtitle
    /// sources, dubbed last absolutely regardless of
    /// quality; see StreamInfo.sourceCategory), then
    /// quality inside the category, then SIZE inside
    /// that quality (build 50: same-quality files, e.g.
    /// the 4K group, largest first), then the language
    /// tier, then every preference below (remux/HDR/
    /// audio/…) as the tiebreaker. Unknown size sits
    /// below every stated size in its quality group.
    /// Band widths: language step 2000 > the clamped
    /// preference spread (±900); size step 200000/GB
    /// (capped 1000 GB) > the whole language range
    /// (0…5) plus that spread for any size gap over
    /// ~0.06 GB; quality step 400M > the whole size
    /// range plus language plus spread; category step
    /// 2B > the whole quality range (0…4) plus size,
    /// language and spread. Auto-select
    /// (best/bestIgnoringFilters) reads this same score,
    /// so it follows the same order; nothing is hidden.
    /// Build 45: a season pack (see
    /// StreamInfo.isSeasonPack) sits in its own band
    /// BELOW dubbed-last (-20B, under every category
    /// band), so auto-select never picks a pack while a
    /// real episode exists; packs keep their relative
    /// order among themselves. `episodeRuntimeMinutes`
    /// nil (movie / unknown context) demotes nothing.
    static func score(info: StreamInfo, stream: AddonStream,
                      settings: CustomizationSettings,
                      originalLanguage: String? = nil,
                      episodeRuntimeMinutes: Int? = nil)
        -> Double {
        guard stream.isPlayable
                || (stream.isDebridResolvable
                    && settings.debridProvider != .none)
        else { return -.infinity }
        var score = 0.0
        // Debrid resolution adds latency/uncertainty vs a direct
        // link of the same quality.
        if !stream.isPlayable { score -= 5 }

        // Quality vs preference
        let wantedRank: Int?
        switch settings.preferredQuality {
        case .auto: wantedRank = nil
        case .uhd4k: wantedRank = 4
        case .fullHD: wantedRank = 3
        case .hd: wantedRank = 2
        }
        if let wantedRank {
            if info.qualityRank == wantedRank {
                score += 40
            } else if info.qualityRank > wantedRank {
                score += 25 - Double(info.qualityRank - wantedRank) * 4
            } else if info.qualityRank > 0 {
                score -= Double(wantedRank - info.qualityRank) * 18
            }
        } else {
            score += Double(info.qualityRank) * 14
        }

        if info.isRemux {
            score += settings.preferRemuxStreams ? 30 : 6
        }

        // HDR: Rakan's LG C2 does Dolby Vision/HDR10/HLG, not HDR10+
        // (HDR10+ still plays its HDR10 base layer, so it ranks as HDR10).
        switch info.hdr {
        case .dolbyVision:
            score += settings.preferDolbyVision ? 30 : 14
        case .hdr10Plus, .hdr10:
            score += 18
        case .hlg:
            score += 12
        case .sdr, .unknown:
            break
        }

        // Audio codec preference
        let audio = info.audioLabel.lowercased()
        switch settings.preferredAudioCodec {
        case .trueHD where audio.contains("truehd"): score += 14
        case .dts where audio.contains("dts"): score += 14
        case .eac3 where audio.contains("e-ac-3"): score += 14
        case .auto:
            if audio.contains("truehd") { score += 10 }
            else if audio.contains("dts-hd") || audio.contains("dts:x") {
                score += 8
            } else if audio.contains("atmos") { score += 7 }
            else if !audio.isEmpty { score += 3 }
        default:
            break
        }

        // Preferred audio language hint in the title
        let preferred = settings.preferredAudioLanguage.lowercased()
        if preferred != "original" {
            if info.languageHints.contains(preferred)
                || info.languageHints.contains("multi") {
                score += 10
            }
        }

        // Size cap: over the cap is a heavy penalty, not a hard exclude,
        // so one-click play still works when nothing else exists.
        if settings.maxStreamSizeGB > 0, let size = info.sizeGB {
            if size > settings.maxStreamSizeGB {
                score -= 60 + (size - settings.maxStreamSizeGB)
            } else {
                score += 4
            }
        }

        // Direct links with proxy headers cannot go to Infuse; slight
        // penalty only when Infuse is the chosen player.
        if settings.playerPreference == .externalInfuse,
           !stream.requestHeaders.isEmpty {
            score -= 25
        }

        // Preferred HDR type for auto-select.
        switch settings.autoPreferredHDR {
        case .any: break
        case .dolbyVision where info.hdr == .dolbyVision: score += 16
        case .hdr10 where info.hdr == .hdr10 || info.hdr == .hdr10Plus:
            score += 16
        case .hdr10Plus where info.hdr == .hdr10Plus: score += 16
        case .sdr where info.hdr == .sdr || info.hdr == .unknown:
            score += 8
        default: break
        }
        if info.isLowQualitySource { score -= 35 }

        if info.isCachedHint { score += 5 }
        if info.codecLabel == "HEVC" || info.codecLabel == "AV1" {
            score += 2
        }
        // Lexicographic bands (see the doc comment above):
        // category first (dubbed last absolutely), then
        // quality, then size largest-first inside the
        // quality, then language tier, then preferences.
        // The clamp only binds on an absurd over-cap size
        // penalty; ordinary preference scores sit far
        // inside ±900, so their order is unchanged.
        let preference = min(max(score, -900), 900)
        // Season-pack band below dubbed-last (see above).
        let packBand = info.isSeasonPack(
            episodeRuntimeMinutes: episodeRuntimeMinutes)
            ? -20_000_000_000.0 : 0.0
        // Unknown size = -1 GB: below every stated size
        // in the same quality group, never above one.
        let sizeBand = min(info.sizeGB ?? -1, 1_000)
            * 200_000
        return packBand
            - Double(info.sourceCategory(
                    originalLanguage: originalLanguage))
                * 2_000_000_000
            + Double(info.qualityRank) * 400_000_000
            + sizeBand
            + Double(info.languageTier(
                originalLanguage: originalLanguage)) * 2_000
            + preference
    }

    /// Streams in exactly the order the add-ons returned them
    /// (group order = installed order, order inside a group =
    /// the add-on's own/filter order), scored but NOT
    /// reordered. Exact duplicates from the same add-on (same
    /// URL, or same infoHash+fileIdx) collapse to their first
    /// occurrence; the same stream from a different add-on is
    /// a different entry and stays.
    static func rank(
        groups: [(addon: InstalledAddon, streams: [AddonStream])],
        settings: CustomizationSettings,
        originalLanguage: String? = nil,
        episodeRuntimeMinutes: Int? = nil
    ) -> [RankedStream] {
        var ranked: [RankedStream] = []
        var seen: Set<String> = []
        for group in groups {
            for stream in group.streams {
                let key = group.addon.id + "|" + stream.dedupKey
                guard seen.insert(key).inserted else { continue }
                // Cached parse: only newly arrived streams
                // pay tokenize/regex; re-ranks on partial
                // arrivals reuse everything already seen.
                let info = parsedInfo(for: stream)
                ranked.append(RankedStream(
                    addonID: group.addon.id,
                    addonName: group.addon.manifest.name,
                    stream: stream,
                    info: info,
                    score: score(
                        info: info, stream: stream,
                        settings: settings,
                        originalLanguage: originalLanguage,
                        episodeRuntimeMinutes:
                            episodeRuntimeMinutes),
                    signature: signature(
                        addonName: group.addon.manifest.name,
                        info: info)))
            }
        }
        return ranked
    }

    /// Applies the chosen sort order to the sources list.
    ///
    /// Rakan's rule (build 44): source category first
    /// (original+Arabic subs > add-on sources >
    /// embedded-subtitle sources > dubbed last absolutely
    /// regardless of quality — see
    /// StreamInfo.sourceCategory(originalLanguage:)),
    /// then quality inside the category, then size
    /// largest-first inside that quality (build 50:
    /// the 4K files together, biggest to smallest;
    /// unknown size last in its quality group), then
    /// the language tier. No release/binge continuity or
    /// server memory outranks that order. Nothing is
    /// hidden; every source stays, ties keep add-on
    /// order (Swift's sort is stable). This is the
    /// default list order: the persisted default sort is
    /// `.addonOrder`, so that case applies the rule
    /// instead of returning raw add-on order. `.smart`
    /// reaches the same order through the banded score,
    /// with preferences breaking ties inside a tier. An
    /// explicitly chosen `.size` order is otherwise
    /// EXEMPT (the user's choice wins): size first,
    /// quality/language only break size ties. Build 45
    /// exception to that exemption: a season pack stays
    /// LAST in every order, size included — Rakan's
    /// priority is a real episode, and a pack's huge
    /// size is exactly what would otherwise float it to
    /// the top of a size sort. Packs order among
    /// themselves by the chosen order's own keys.
    static func sorted(_ ranked: [RankedStream],
                       order: StreamSortOrder,
                       originalLanguage: String? = nil,
                       episodeRuntimeMinutes: Int? = nil)
        -> [RankedStream] {
        // 1 = real episode (or movie), 0 = season pack.
        func realFirst(_ ranked: RankedStream) -> Int {
            ranked.info.isSeasonPack(
                episodeRuntimeMinutes: episodeRuntimeMinutes)
                ? 0 : 1
        }
        switch order {
        case .smart:
            // Score bands already encode category >
            // quality > size > language > preferences;
            // realFirst keeps packs below episode files.
            return ranked.sorted {
                (realFirst($0), $0.score)
                    > (realFirst($1), $1.score)
            }
        case .quality, .addonOrder:
            return ranked.sorted {
                (realFirst($0),
                 -$0.info.sourceCategory(
                    originalLanguage: originalLanguage),
                 $0.info.qualityRank,
                 $0.info.sizeGB ?? -1,
                 $0.info.languageTier(
                    originalLanguage: originalLanguage))
                    > (realFirst($1),
                       -$1.info.sourceCategory(
                        originalLanguage: originalLanguage),
                       $1.info.qualityRank,
                       $1.info.sizeGB ?? -1,
                       $1.info.languageTier(
                        originalLanguage: originalLanguage))
            }
        case .size:
            return ranked.sorted {
                (realFirst($0),
                 ($0.info.sizeGB ?? -1),
                 Double($0.info.qualityRank),
                 Double($0.info.languageTier(
                    originalLanguage: originalLanguage)))
                    > (realFirst($1),
                       ($1.info.sizeGB ?? -1),
                       Double($1.info.qualityRank),
                       Double($1.info.languageTier(
                        originalLanguage: originalLanguage)))
            }
        }
    }

    /// Hard auto-select filters (settings): quality window,
    /// only-4K-remux, exclude CAM/TS/SD, max file size.
    /// A stated quality window requires positive evidence:
    /// unknown quality used to slip past both the minimum
    /// (auto-playing below the floor the user set) and the
    /// maximum (auto-playing a possible 4K over a bandwidth
    /// cap). Unknown SIZE still passes the size cap — many
    /// add-ons omit it, and the score penalty covers the rest.
    static func passesAutoFilters(info: StreamInfo,
                                  settings: CustomizationSettings)
        -> Bool {
        if settings.autoOnly4KRemux {
            guard info.qualityRank == 4, info.isRemux else {
                return false
            }
        }
        if settings.autoMinQualityRank > 0,
           info.qualityRank < settings.autoMinQualityRank {
            return false
        }
        if settings.autoMaxQualityRank < 4,
           info.qualityRank == 0
            || info.qualityRank > settings.autoMaxQualityRank {
            return false
        }
        if settings.autoExcludeLowQuality,
           info.isLowQualitySource || info.qualityRank == 1 {
            return false
        }
        if settings.maxStreamSizeGB > 0, let size = info.sizeGB,
           size > settings.maxStreamSizeGB {
            return false
        }
        return true
    }

    /// The one-click smart pick: best playable stream that also
    /// passes the auto-select quality filters, if any.
    static func best(
        groups: [(addon: InstalledAddon, streams: [AddonStream])],
        settings: CustomizationSettings,
        originalLanguage: String? = nil,
        episodeRuntimeMinutes: Int? = nil
    ) -> RankedStream? {
        // The pack band in score() keeps a season pack
        // from ever being the pick while a real episode
        // passes the same filters.
        rank(groups: groups, settings: settings,
             originalLanguage: originalLanguage,
             episodeRuntimeMinutes: episodeRuntimeMinutes)
            .filter {
                isAutoCandidate(stream: $0.stream,
                                settings: settings)
                    && passesAutoFilters(info: $0.info,
                                         settings: settings)
            }
            .enumerated()
            .max { ($0.element.score, -$0.offset)
                < ($1.element.score, -$1.offset) }?.element
    }

    /// Best playable stream ignoring auto filters (for explaining
    /// "nothing matched your filters" while offering manual choice).
    static func bestIgnoringFilters(
        groups: [(addon: InstalledAddon, streams: [AddonStream])],
        settings: CustomizationSettings,
        originalLanguage: String? = nil,
        episodeRuntimeMinutes: Int? = nil
    ) -> RankedStream? {
        rank(groups: groups, settings: settings,
             originalLanguage: originalLanguage,
             episodeRuntimeMinutes: episodeRuntimeMinutes)
            .filter {
                isAutoCandidate(stream: $0.stream,
                                settings: settings)
            }
            .enumerated()
            .max { ($0.element.score, -$0.offset)
                < ($1.element.score, -$1.offset) }?.element
    }

    /// Stable signature for server memory (no expiring URL).
    static func signature(addonName: String, info: StreamInfo) -> String {
        [addonName, info.qualityLabel,
         info.isRemux ? "remux" : "web", info.hdr.rawValue,
         info.codecLabel, info.audioLabel]
            .joined(separator: "|")
    }
}
