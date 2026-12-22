import Foundation

enum AutomaticCorrection {
    struct Spelling {
        let text: String
        let word: String
        let kind: FixKind
    }

    private static let missingHyphens = [
        "почемуто": "почему-то", "чтото": "что-то", "ктото": "кто-то",
        "както": "как-то", "зачемто": "зачем-то", "когдато": "когда-то",
    ]

    private static let gluedRussianPronouns: Set<String> = [
        "нас", "вас", "них", "ней", "нем", "мне", "нам", "вам", "тебя", "меня", "него", "нее", "всех",
    ]
    private static let gluedPrepositions: Set<String> = ["у", "в", "к", "с"]
    private static let gluedNamePrepositions: Set<Character> = ["у", "в", "к", "с", "о"]

    static func spelling(current: String, alternative: String, model: LanguageModel,
                         other: LanguageModel?, rules: RuleBook) -> Spelling? {
        let prefix = current.prefix(while: \.isPunctuation)
        let remainder = current.dropFirst(prefix.count)
        let suffixLength = remainder.reversed().prefix(while: \.isPunctuation).count
        let word = String(remainder.dropLast(suffixLength))
        let normalized = normalizeWord(word)
        guard model.isWord(normalized) else { return nil }

        let altWord = alternative.count == current.count
            ? String(alternative.dropFirst(prefix.count).dropLast(suffixLength)) : alternative
        let spelling: (replacement: String, kind: FixKind)
        let inDictionary = model.score(normalized) != nil
        let needsCaseNormalization = (hasDoubleCapital(word) || (model.lang == .ru && hasShiftedSecondLetter(word)))
            && !rules.blocks(normalized, lang: model.lang, kind: .caseFix)
        if inDictionary && needsCaseNormalization {
            spelling = (word.prefix(1).uppercased() + word.dropFirst().lowercased(), .caseFix)
        } else if !rules.blocks(normalized, lang: model.lang, kind: .spell),
                  model.lang == .ru, let casing = SpellCorrector.Casing(word, lang: .ru),
                  let fixed = missingHyphens[normalized], model.score(fixed) != nil {
            spelling = (casing.apply(fixed), .spell)
        } else if !rules.blocks(normalized, lang: model.lang, kind: .spell),
                  model.lang == .ru, let split = splitGluedRussianWords(word, normalized: normalized, model: model) {
            spelling = (split, .spell)
        } else if !inDictionary, !rules.blocks(normalized, lang: model.lang, kind: .spell),
                  let split = splitPrepositionFromName(word, normalized: normalized, model: model) {
            spelling = (split, .spell)
        } else if !rules.blocks(normalized, lang: model.lang, kind: .spell),
                  let fixed = SpellCorrector.correction(for: word, alternative: altWord, model: model, other: other),
                  SpellCorrector.knownMisspellings[model.lang.rawValue]?[normalized] != nil
                      || !WordForms.hasKnownSiblings(normalized, model: model) {
            // "баги" is a form of "баг", not a typo of "беги": an unknown word whose stem
            // has dictionary forms is a missing inflection, not a slip of the finger.
            spelling = (fixed, .spell)
        } else if needsCaseNormalization,
                  WordForms.hasKnownSiblings(normalized, model: model)
                      || (normalized.count >= 5 && model.ngramScore(normalized) > -2.0) {
            spelling = (word.prefix(1).uppercased() + word.dropFirst().lowercased(), .caseFix)
        } else {
            return nil
        }
        return Spelling(text: prefix + spelling.replacement + current.suffix(suffixLength),
                        word: normalized, kind: spelling.kind)
    }

    static func normalizeTransferredCase(_ word: String, lang: Lang, model: LanguageModel?, rules: RuleBook) -> String {
        let normalized = normalizeWord(word)
        guard hasDoubleCapital(word), !rules.blocks(normalized, lang: lang, kind: .caseFix) else { return word }
        if let model {
            let valid = model.score(normalized) != nil
                || WordForms.hasKnownSiblings(normalized, model: model)
                || (normalized.count >= 5 && model.ngramScore(normalized) > -2.0)
            guard valid else { return word }
        }
        return word.prefix(1) + word.dropFirst().lowercased()
    }

    private static func splitGluedRussianWords(_ word: String, normalized: String, model: LanguageModel) -> String? {
        guard model.score(normalized) == nil,
              !WordForms.hasKnownSiblings(normalized, model: model),
              let casing = SpellCorrector.Casing(word, lang: .ru) else { return nil }
        if normalized.hasPrefix("не"), normalized.count >= 6 {
            let rest = String(normalized.dropFirst(2))
            if (model.score(rest) ?? 0) >= 5.0 {
                return casing.apply("не " + rest)
            }
        }
        if let first = normalized.first.map(String.init), gluedPrepositions.contains(first) {
            let rest = String(normalized.dropFirst())
            if gluedRussianPronouns.contains(rest) {
                return casing.apply(first + " " + rest)
            }
        }
        if normalized.hasSuffix("в"), normalized.count >= 6 {
            let stem = String(normalized.dropLast())
            if let stemLast = stem.last,
               !SpellCorrector.areNeighbours(stemLast, "в"),
               (stemLast == "ь" || stem.hasSuffix("ия") || stem.hasSuffix("ие") || stem.hasSuffix("ая")),
               (model.score(stem) ?? 0) >= 3.8 {
                return casing.apply(stem + " в")
            }
        }
        return nil
    }

    /// "вБенидорм" → "в Бенидорм": the capital marks where the name starts. A late Shift
    /// ("кИрилл") is told apart by the dictionary, or by which reading looks more like a word.
    private static func splitPrepositionFromName(_ word: String, normalized: String, model: LanguageModel) -> String? {
        guard model.lang == .ru, hasShiftedSecondLetter(word), let first = word.first,
              gluedNamePrepositions.contains(first) else { return nil }
        let name = String(normalized.dropFirst())
        let nameIsWord = (model.spellingScore(name) ?? 0) >= 3.0 || WordForms.hasKnownSiblings(name, model: model)
        let nameLooksBetter = name.count >= 5 && model.ngramScore(name) - model.ngramScore(normalized) >= 0.1
        guard nameIsWord || nameLooksBetter else { return nil }
        return "\(first) \(word.dropFirst())"
    }

    static func layoutWithSpelling(_ plan: CorrectionPlan, currentLang: Lang,
                                   classifier: Classifier, rules: RuleBook) -> CorrectionPlan? {
        let curChars = Array(plan.currentWord)
        let altChars = Array(plan.alternativeWord)
        guard curChars.count == altChars.count else { return nil }
        var lead = 0
        while lead < curChars.count, !curChars[lead].isLetter, !altChars[lead].isLetter { lead += 1 }
        var trail = curChars.count
        while trail > lead, !curChars[trail - 1].isLetter, !altChars[trail - 1].isLetter { trail -= 1 }
        guard lead < trail else { return nil }
        let curBody = String(curChars[lead..<trail])
        let altBody = String(altChars[lead..<trail])
        let current = normalizeWord(curBody)
        let alternative = normalizeWord(altBody)
        guard let source = classifier.models[currentLang], let target = classifier.models[currentLang.other],
              (5...SpellCorrector.maxLength).contains(current.count),
              current.allSatisfy({ source.letters.contains($0) }),
              alternative.allSatisfy({ target.letters.contains($0) }),
              alternative.count == current.count, SpellCorrector.Casing(curBody, lang: currentLang) != nil,
              source.score(current) == nil, target.score(alternative) == nil,
              !rules.blocks(current, lang: source.lang, kind: .layout),
              !rules.blocks(current, lang: source.lang, kind: .spell),
              !rules.blocks(alternative, lang: target.lang, kind: .spell) else { return nil }
        let targetLikelihood = target.ngramScore(alternative)
        guard targetLikelihood >= -2.2, targetLikelihood - source.ngramScore(current) >= 0.1,
              let fixed = classifier.spellingInOtherLayout(current: curBody, alternative: altBody,
                                                           currentLang: currentLang),
              (target.score(normalizeWord(fixed)) ?? 0) >= 4.5 else { return nil }
        let targetPrefix = String(altChars[..<lead])
        let targetSuffix = String(altChars[trail...])
        return CorrectionPlan(prefix: plan.prefix + targetPrefix, currentWord: curBody, alternativeWord: fixed,
                              suffix: targetSuffix + plan.suffix, decision: Decision(convert: true, reason: "other-typo"))
    }

    static func hasDoubleCapital(_ word: String) -> Bool {
        let chars = Array(word)
        return chars.count >= 3 && !SpellCorrector.startsWithAcronym(word)
            && chars[0].isUppercase && chars[1].isUppercase
            && chars.dropFirst(2).contains(where: \.isLowercase)
            && chars.dropFirst(2).allSatisfy({ !$0.isLetter || $0.isLowercase })
    }

    static func hasShiftedSecondLetter(_ word: String) -> Bool {
        let chars = Array(word)
        return chars.count >= 4
            && chars[0].isLowercase && chars[1].isUppercase
            && chars.dropFirst(2).contains(where: \.isLowercase)
            && chars.dropFirst(2).allSatisfy({ !$0.isLetter || $0.isLowercase })
    }
}

/// Russian is inflected: the frequency list holds the common forms of a word, not all of
/// them. A word whose stem appears in the list with two other endings is treated as a
/// real form. Measured on held-out dictionary words: ~58% of valid missing forms are
/// protected, ~8% of random one-letter typos are left alone (mostly ending changes,
/// which are risky to "fix" automatically anyway).
enum WordForms {
    private static let endings: [String] = {
        let list = """
        а я о е ы и у ю ь й ам ям ами ями ах ях ов ев ей ой ом ем ую юю ая яя ое ее ые ие ого его ому ему
        ым им ых их ть ти л ла ло ли ет ют ит ят ешь ишь ете ите ал ял ил ел ала ила ела ться тся ся сь ут ат
        """
        let unique = Set(list.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init))
        return [""] + unique.sorted { $0.count > $1.count }
    }()

    static func hasKnownSiblings(_ word: String, model: LanguageModel) -> Bool {
        guard model.lang == .ru else { return false }
        for ending in endings where ending.isEmpty || word.hasSuffix(ending) {
            let stem = String(word.dropLast(ending.count))
            guard stem.count >= 3 else { continue }
            var found = 0
            for other in endings where other != ending {
                guard let score = model.score(stem + other), score >= 2.5 else { continue }
                found += 1
                if found >= 2 { return true }
            }
        }
        return false
    }
}
