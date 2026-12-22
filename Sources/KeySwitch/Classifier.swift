import Foundation

/// Two languages we care about.
enum Lang: String, CaseIterable, Codable {
    case ru, en
    var other: Lang { self == .ru ? .en : .ru }
    var label: String { self == .ru ? "RU" : "EN" }
}

/// Thresholds calibrated on frequency lists (see tools/classifier.py).
enum Thresholds {
    static let freqMargin: Float = 2.0      // both readings are real words: other must be 100x more frequent
    static let clearFreqMargin: Float = 2.5 // ...and ~300x more frequent than a rare token is a sure slip ("nfr" → "так")
    static let rareScore: Float = 3.5       // below this a dictionary "word" is usually an abbreviation or layout junk
    static let ngramMargin: Float = 0.6     // neither reading is in a dictionary: avg log-prob gap per char
    static let ngramFloor: Float = -3.3     // the other reading must look at least this "word-like"
    static let minNgramLength = 3
    static let shortRareScore: Float = 4.3  // a 2–3 letter "word" below this is an abbreviation or junk ("gn", "bt", "lp")
    static let customScore: Float = 6.0     // words from custom_*.txt
    static let learnedScore: Float = 7.5    // words learned from your corrections
}

func normalizeWord(_ s: String) -> String {
    s.lowercased().precomposedStringWithCanonicalMapping.replacingOccurrences(of: "ё", with: "е")
}

/// Dictionary + character trigram model for one language.
final class LanguageModel {
    let lang: Lang
    let letters: Set<Character>
    let vowels: Set<Character>
    let wordChars: Set<Character>
    private(set) var words: [String: Float] = [:]
    private(set) var learnedWords: Set<String> = []
    /// Learned words that no bundled or personal list contains.
    private var learnedOnly: Set<String> = []
    /// Dictionary scores of learned words, before learning raised them.
    private var baseScores: [String: Float] = [:]
    private var tri: [String: Float] = [:]
    private var ctx: [String: Float] = [:]
    private let vocabSize: Float

    init(lang: Lang) {
        self.lang = lang
        switch lang {
        case .ru:
            letters = Set("абвгдежзийклмнопрстуфхцчшщъыьэюя")
            vowels = Set("аеёиоуыэюя")
            wordChars = letters.union(["-"])
        case .en:
            letters = Set("abcdefghijklmnopqrstuvwxyz")
            vowels = Set("aeiouy")
            wordChars = letters.union(["-", "'"])
        }
        vocabSize = Float(wordChars.count + 1)
    }

    /// `word<TAB>score` lines, score = log10(per-billion frequency).
    func loadFrequencyList(_ url: URL) throws {
        let text = try String(contentsOf: url, encoding: .utf8)
        var dict = [String: Float](minimumCapacity: 90_000)
        text.enumerateLines { line, _ in
            guard let tab = line.firstIndex(of: "\t") else { return }
            let w = String(line[..<tab])
            let s = Float(line[line.index(after: tab)...]) ?? 0
            dict[w] = s
        }
        for (w, s) in dict { words[w] = max(words[w] ?? 0, s) }
    }

    /// Plain word lists: whitespace separated, lines starting with # are comments.
    func loadWordList(_ url: URL, score: Float) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        text.enumerateLines { line, _ in
            if line.hasPrefix("#") { return }
            for raw in line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "," }) {
                self.add(String(raw), score: score)
            }
        }
    }

    func add(_ raw: String, score: Float) {
        let w = normalizeWord(raw)
        guard isWord(w) else { return }
        words[w] = max(words[w] ?? 0, score)
    }

    func addLearned(_ raw: String) {
        let w = normalizeWord(raw)
        guard isWord(w) else { return }
        if learnedWords.insert(w).inserted {
            if let base = words[w] { baseScores[w] = base } else { learnedOnly.insert(w) }
        }
        words[w] = max(words[w] ?? 0, Thresholds.learnedScore)
    }

    func isLearned(_ raw: String) -> Bool {
        learnedWords.contains(normalizeWord(raw))
    }

    func trainNgrams() {
        var tri = [String: Float](minimumCapacity: 24_000)
        var ctx = [String: Float](minimumCapacity: 2_000)
        for (w, s) in words {
            let t = Array("^^" + w + "$")
            for i in 2..<t.count {
                tri[String(t[(i - 2)...i]), default: 0] += s
                ctx[String(t[(i - 2)..<i]), default: 0] += s
            }
        }
        self.tri = tri
        self.ctx = ctx
    }

    func ngramScore(_ w: String) -> Float {
        let t = Array("^^" + w + "$")
        var lp: Float = 0
        var n: Float = 0
        for i in 2..<t.count {
            let g = tri[String(t[(i - 2)...i])] ?? 0
            let c = ctx[String(t[(i - 2)..<i])] ?? 0
            lp += log10f((g + 0.1) / (c + 0.1 * vocabSize))
            n += 1
        }
        return lp / n
    }

    func score(_ w: String) -> Float? { words[w] }

    /// Score of `w` as the *result* of an automatic typo fix. Words that are known only because
    /// they were learned from corrections (names, but also typos once taught by accident) are
    /// never typed instead of what the user wrote: "Зубраткин" must not become "Зурбаткин".
    func spellingScore(_ w: String) -> Float? { learnedOnly.contains(w) ? nil : baseScores[w] ?? words[w] }

    func isWord(_ w: String) -> Bool {
        !w.isEmpty && w.allSatisfy { wordChars.contains($0) } && w.contains { letters.contains($0) }
    }

    /// Strips leading/trailing characters that are not letters of this language ("hello," -> "hello").
    func core(_ s: String) -> String {
        var chars = Array(s)
        while let f = chars.first, !letters.contains(f) { chars.removeFirst() }
        while let l = chars.last, !letters.contains(l) { chars.removeLast() }
        return String(chars)
    }
}

struct Decision {
    let convert: Bool
    let reason: String
    let confident: Bool

    init(convert: Bool, reason: String, confident: Bool = true) {
        self.convert = convert
        self.reason = reason
        self.confident = confident
    }
}

struct CorrectionPlan {
    let prefix: String
    let currentWord: String
    let alternativeWord: String
    let suffix: String
    let decision: Decision

    init(prefix: String = "", currentWord: String, alternativeWord: String, suffix: String, decision: Decision) {
        self.prefix = prefix
        self.currentWord = currentWord
        self.alternativeWord = alternativeWord
        self.suffix = suffix
        self.decision = decision
    }
}

final class Classifier {
    let models: [Lang: LanguageModel]

    init(models: [Lang: LanguageModel]) { self.models = models }

    /// Loads bundled dictionaries + your editable custom lists + learned words.
    static func load(dictionaryDir: URL, userDir: URL?, learned: [Lang: [String]]) throws -> Classifier {
        var models: [Lang: LanguageModel] = [:]
        for lang in Lang.allCases {
            let m = LanguageModel(lang: lang)
            try m.loadFrequencyList(dictionaryDir.appendingPathComponent("\(lang.rawValue).tsv"))
            m.loadWordList(dictionaryDir.appendingPathComponent("custom_\(lang.rawValue).txt"), score: Thresholds.customScore)
            if let userDir {
                m.loadWordList(userDir.appendingPathComponent("my_\(lang.rawValue).txt"), score: Thresholds.customScore)
            }
            for w in learned[lang] ?? [] { m.addLearned(w) }
            m.trainNgrams()
            models[lang] = m
        }
        return Classifier(models: models)
    }

    func learn(_ word: String, lang: Lang) {
        models[lang]?.addLearned(word)
    }

    func spellingInOtherLayout(current: String, alternative: String, currentLang: Lang) -> String? {
        guard let source = models[currentLang], let target = models[currentLang.other],
              source.score(source.core(normalizeWord(current))) == nil,
              target.score(target.core(normalizeWord(alternative))) == nil else { return nil }
        return SpellCorrector.correction(for: alternative, alternative: current, model: target, other: source)
    }

    /// `current`: the word as the active layout produced it. `alternative`: same keys in the other layout.
    func decide(current: String, alternative: String, currentLang: Lang, contextLang: Lang? = nil) -> Decision {
        guard let cur = models[currentLang], let oth = models[currentLang.other] else {
            return Decision(convert: false, reason: "no-model")
        }
        let wc = cur.core(normalizeWord(current))
        let wo = oth.core(normalizeWord(alternative))
        // Pure punctuation ("...", ",") or tokens like URLs: never touch.
        guard !wc.isEmpty || current.contains(where: { $0.isLetter }) else {
            return Decision(convert: false, reason: "no-letters")
        }
        guard oth.isWord(wo) else { return Decision(convert: false, reason: "other-not-alpha") }
        // "аааааа", "ммм": a stretched letter is a sound, not a word typed in the wrong layout.
        if wo.count >= 3, Set(wo).count == 1 { return Decision(convert: false, reason: "repeated-letter") }

        var freqMargin = Thresholds.freqMargin
        var ngramMargin = Thresholds.ngramMargin
        if contextLang == oth.lang {
            freqMargin = max(0.8, freqMargin - 0.8)
            ngramMargin = max(0.25, ngramMargin - 0.25)
        }

        let curNormalized = normalizeWord(current)
        let curRawOK = cur.isWord(curNormalized)
        let curOK = cur.isWord(wc)
        let sc = curOK ? cur.score(wc) : nil
        let so = oth.score(wo)

        let rawCur = Array(current)
        let rawAlt = Array(alternative)
        // Short 2–5 letter ALL CAPS tokens ("ТЗ", "МСБ", "РФ", "КП", "API") are intentional abbreviations.
        let curLetters = rawCur.filter(\.isLetter)
        if (2...5).contains(curLetters.count),
           curLetters.allSatisfy(\.isUppercase),
           curLetters.contains(where: { $0.lowercased() != String($0) }) {
            return Decision(convert: false, reason: "all-caps-abbr")
        }
        // "ютуб" → ".ne,", "жим" → ";bv", "тееб" → "ntt,", "веб" → "dt,", "пож" → "gj;":
        // Russian letters must never convert into non-word English punctuation.
        if let t = rawCur.first, let a = rawAlt.first, t.isLetter, Self.letterKeyPunctuation.contains(a) {
            return Decision(convert: false, reason: "lead-junk")
        }
        if currentLang == .ru {
            for (t, a) in zip(rawCur.dropFirst(), rawAlt.dropFirst()) {
                if t.isLetter, Self.letterKeyPunctuation.contains(a) {
                    return Decision(convert: false, reason: "punct-junk")
                }
            }
        }
        // ",then" = "берут", ";bv" = "жим": no word starts with a key that is a letter in the other
        // layout. Taken when the typed core is rare, or the context or frequency agrees.
        if let t = rawCur.first, let a = rawAlt.first, Self.letterKeyPunctuation.contains(t), a.isLetter,
           wo.count >= 3, wo == normalizeWord(alternative) {
            let wordLike = so != nil || oth.ngramScore(wo) > -1.6
            let curRare = sc.map { $0 < Thresholds.rareScore + 0.5 } ?? true
            if wordLike, curRare || contextLang == oth.lang || (so ?? 0) >= (sc ?? 0) {
                return Decision(convert: true, reason: "lead-letter")
            }
        }

        switch (sc, so) {
        case (.some, .none):
            return Decision(convert: false, reason: "cur-dict")
        case (.none, .some):
            if wo.count == 1 {
                return Decision(convert: false, reason: "single-letter")
            }
            // "пт" → "gn", "зп" → "lp"-like junk: a short Russian abbreviation is no dictionary word,
            // and the other reading is a rare token. Cautious mode keeps it and offers the fix.
            if let o = so, wo.count <= 3, o < Thresholds.shortRareScore {
                return Decision(convert: true, reason: "rare-short", confident: false)
            }
            return Decision(convert: true, reason: "other-dict")
        case let (.some(c), .some(o)):
            let learnedTarget = oth.isLearned(wo) && !cur.isLearned(wc)
            // The frequency lists carry layout junk typed by others ("nfr" = "так", "dct" = "все").
            // A rare 3+ letter token whose other reading is a very common word is not ambiguous.
            // Length is the other reading's: in ",sk" = "был" the comma is a letter key.
            // A typed token that needs punctuation to spell the other word is not an English word
            // at all ("'nj" = "это", "'ne" = "эту", "dc." = "всю"), so a 10x lead suffices there.
            let punctuationSpellsWord = curNormalized.contains { !cur.letters.contains($0) }
                && wo.count == normalizeWord(alternative).count
            let effectiveMargin: Float = (punctuationSpellsWord && c < 4.6 && wo.count >= 3)
                ? min(freqMargin, 1.0) : freqMargin
            let favorsOther = o - c >= effectiveMargin || (learnedTarget && c < 5.0 && o > c)
            let clearLearned = learnedTarget && favorsOther && wo.count >= 2 && c < 5.0
            let clear = clearLearned || (favorsOther && wo.count >= 3
                && ((o - c >= Thresholds.clearFreqMargin && c < Thresholds.rareScore)
                    || (punctuationSpellsWord && c < 4.6)))
            return Decision(convert: favorsOther, reason: favorsOther ? "freq" : "both-dict", confident: clear)
        case (.none, .none):
            guard wo.count >= Thresholds.minNgramLength, oth.vowels.contains(where: { wo.contains($0) }) else {
                return Decision(convert: false, reason: "short")
            }
            let ngo = oth.ngramScore(wo)
            let ngc: Float = curOK ? cur.ngramScore(wc) : -9
            let gap = ngo - ngc
            if ngo > Thresholds.ngramFloor && gap >= ngramMargin {
                let confident = !curOK
                    || (!curRawOK && ngo > -2.0 && wo.count >= 4)
                    || (wo.count >= 5 && ngo >= -1.8 && gap >= 0.75)
                    || (wo.count >= 4 && ngo >= -2.2 && gap >= 0.9)
                return Decision(convert: true, reason: "ngram", confident: confident)
            }
            // When leading/trailing layout-letter punctuation (e.g. '[' -> 'х' in "[jnabrc") makes the
            // raw token invalid in the current layout, a solid n-gram lead over the stripped core suffices.
            if !curRawOK, curOK, ngo > -2.0, gap >= 0.35, wo.count >= 4 {
                return Decision(convert: true, reason: "ngram", confident: true)
            }
            return Decision(convert: false, reason: "ngram-no")
        }
    }

    /// A short Russian token whose English reading is a rare abbreviation or a guess ("тег" → "ntu",
    /// "лда" → "klf") needs your tap even where fixes are fully automatic, unless the previous
    /// word was typed in the wrong layout too.
    static func needsConfirmation(_ plan: CorrectionPlan, currentLang: Lang, contextLang: Lang?) -> Bool {
        guard currentLang == .ru, contextLang != .en, !plan.decision.confident else { return false }
        return plan.decision.reason == "rare-short"
            || (plan.decision.reason == "ngram" && plan.currentWord.filter(\.isLetter).count <= 3)
    }

    /// Keys that are punctuation in one layout and a letter in the other (",." = "бю", ";" = "ж").
    static let letterKeyPunctuation: Set<Character> = [",", ".", ";", ":", "<", ">", "[", "]", "{", "}", "`", "~"]

    /// A punctuation key can be a letter in the other layout ('.' -> 'ю', '"' -> 'Э').
    /// At a word boundary, keep leading/trailing punctuation runs when the inner
    /// reading is a clear correction and the full alternative is not a known word.
    func plan(current: String, alternative: String, currentLang: Lang, contextLang: Lang? = nil) -> CorrectionPlan {
        let currentChars = Array(current)
        let alternativeChars = Array(alternative)
        guard currentChars.count == alternativeChars.count else {
            return CorrectionPlan(currentWord: current, alternativeWord: alternative, suffix: "",
                                  decision: decide(current: current, alternative: alternative,
                                                   currentLang: currentLang, contextLang: contextLang))
        }
        let paired = Array(zip(currentChars, alternativeChars))
        let prefixCount = paired.prefix(while: Self.isLiteralPunctuation).count
        let suffixCount = paired.dropFirst(prefixCount).reversed().prefix(while: Self.isLiteralPunctuation).count
        let body = prefixCount..<(currentChars.count - suffixCount)
        let inner = planWord(current: String(currentChars[body]), alternative: String(alternativeChars[body]),
                             currentLang: currentLang, contextLang: contextLang)
        return CorrectionPlan(prefix: String(currentChars.prefix(prefixCount)) + inner.prefix,
                              currentWord: inner.currentWord, alternativeWord: inner.alternativeWord,
                              suffix: inner.suffix + String(currentChars.suffix(suffixCount)), decision: inner.decision)
    }

    private static func isLiteralPunctuation(_ pair: (Character, Character)) -> Bool {
        let (typed, alternate) = pair
        return (typed.isPunctuation || typed.isSymbol) && !alternate.isLetter && typed == alternate
    }

    private func planWord(current: String, alternative: String, currentLang: Lang, contextLang: Lang?) -> CorrectionPlan {
        let full = decide(current: current, alternative: alternative, currentLang: currentLang, contextLang: contextLang)
        let currentChars = Array(current)
        let alternativeChars = Array(alternative)
        let fullAlt = models[currentLang.other]?.core(normalizeWord(alternative)) ?? ""
        let fullAltKnown = models[currentLang.other]?.score(fullAlt) != nil

        var trail = currentChars.count
        while trail > 0 {
            let ch = currentChars[trail - 1]
            let alt = alternativeChars[trail - 1]
            guard !ch.isLetter, !ch.isNumber, !ch.isWhitespace,
                  ch != "-", ch != "'", alt.isLetter else { break }
            trail -= 1
        }
        var trailingPlan: CorrectionPlan?
        if trail > 0, trail < currentChars.count, !fullAltKnown {
            let prefixCur = String(currentChars[..<trail])
            let prefixAlt = String(alternativeChars[..<trail])
            let prefixDecision = decide(current: prefixCur, alternative: prefixAlt, currentLang: currentLang, contextLang: contextLang)
            if prefixDecision.convert {
                trailingPlan = CorrectionPlan(currentWord: prefixCur, alternativeWord: prefixAlt,
                                              suffix: String(currentChars[trail...]), decision: prefixDecision)
            }
        }

        // Also unwrap leading (or surrounding) punctuation such as quotes/brackets ("ghbdtn", {ghbdtn})
        // when the full reading isn't a known word in the target dictionary.
        if (!full.convert || full.reason == "ngram"), !fullAltKnown {
            var lead = 0
            while lead < trail {
                let ch = currentChars[lead]
                let alt = alternativeChars[lead]
                guard !ch.isLetter, !ch.isNumber, !ch.isWhitespace,
                      ch != "-", ch != "'", alt.isLetter else { break }
                lead += 1
            }
            if lead > 0, lead < trail {
                let innerCur = String(currentChars[lead..<trail])
                let innerAlt = String(alternativeChars[lead..<trail])
                let innerDecision = decide(current: innerCur, alternative: innerAlt, currentLang: currentLang, contextLang: contextLang)
                let beatsTrailing = trailingPlan == nil || (trailingPlan?.decision.reason == "ngram" && innerDecision.reason != "ngram")
                let beatsFull = !full.convert || innerDecision.reason != "ngram"
                if innerDecision.convert, innerDecision.confident, beatsTrailing, beatsFull {
                    return CorrectionPlan(prefix: String(currentChars[..<lead]),
                                          currentWord: innerCur, alternativeWord: innerAlt,
                                          suffix: String(currentChars[trail...]), decision: innerDecision)
                }
            }
        }
        if let trailingPlan { return trailingPlan }
        return CorrectionPlan(currentWord: current, alternativeWord: alternative, suffix: "", decision: full)
    }

    /// True when an unconverted previous word clearly leans toward the other layout.
    func leansTowardOther(current: String, alternative: String, currentLang: Lang) -> Bool {
        guard let cur = models[currentLang], let oth = models[currentLang.other] else { return false }
        let wc = cur.core(normalizeWord(current))
        let wo = oth.core(normalizeWord(alternative))
        guard oth.isWord(wo) else { return false }
        let curOK = cur.isWord(wc)
        let sc = curOK ? cur.score(wc) : nil
        if let so = oth.score(wo) {
            if let sc { return so - sc >= 1.0 }
            return true
        }
        guard sc == nil, wo.count >= 3 else { return false }
        let ngo = oth.ngramScore(wo)
        let ngc: Float = curOK ? cur.ngramScore(wc) : -9
        return ngo > -2.5 && ngo - ngc >= 0.4
    }

    /// Whether a word before a confidently converted one goes along with it.
    /// Cautious mode takes only words the classifier converts on its own, plus a lone
    /// letter that is no word where it was typed but a common one in the other layout
    /// ("z" → "я", "d" → "в"): on its own it is never converted ("single-letter").
    func shouldPullAlong(current: String, alternative: String, currentLang: Lang, cautious: Bool) -> Bool {
        guard cautious else { return shouldRetroFix(current: current, alternative: alternative, currentLang: currentLang) }
        let own = decide(current: current, alternative: alternative, currentLang: currentLang)
        // A short abbreviation ("пт", "зп") is kept on its own: it is not pulled along either.
        if own.convert { return own.reason != "rare-short" }
        guard let cur = models[currentLang], let oth = models[currentLang.other] else { return false }
        let wc = cur.core(normalizeWord(current))
        let wo = oth.core(normalizeWord(alternative))
        if wo.count == 2, currentLang == .en, oth.isWord(wo), let so = oth.score(wo), so >= 5.5 {
            let sc = cur.isWord(wc) ? (cur.score(wc) ?? 0) : 0
            if so - sc >= 1.5 { return true }
        }
        guard wo.count == 1, oth.isWord(wo), let so = oth.score(wo), so >= 5.0 else { return false }
        return !cur.isWord(wc) || cur.score(wc) == nil
    }

    /// A previous word ("z" before "ghbdtn", or an ambiguous/non-dict word) is converted
    /// together with the next one if its other reading is clearly better than the typed one.
    func shouldRetroFix(current: String, alternative: String, currentLang: Lang) -> Bool {
        guard let cur = models[currentLang], let oth = models[currentLang.other] else { return false }
        let wc = cur.core(normalizeWord(current))
        let wo = oth.core(normalizeWord(alternative))
        guard oth.isWord(wo) else { return false }
        let curOK = cur.isWord(wc)
        let sc = curOK ? cur.score(wc) : nil
        if let so = oth.score(wo) {
            if let sc { return so - sc >= 0.8 }
            return true
        }
        guard sc == nil, wo.count >= 3 else { return false }
        let ngo = oth.ngramScore(wo)
        let ngc: Float = curOK ? cur.ngramScore(wc) : -9
        return ngo > -2.5 && ngo - ngc >= 0.35
    }
}
