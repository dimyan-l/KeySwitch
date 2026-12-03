import AppKit

/// The macOS spell checker knows inflected and rare forms that the bundled frequency
/// lists miss ("баги", "сверить", "сверю"). KeySwitch uses it only as a veto before an
/// automatic change, never as a source of replacements. A local call takes well under
/// a few milliseconds once the checker is warm, so it is safe on the tap's main thread.
enum SystemSpelling {
    private static var languageCodes: [Lang: String]?
    private static var cache: [String: Bool] = [:]
    private static let maxCacheEntries = 4_096
    private static var backoffUntil: TimeInterval = 0

    /// Clears the slow-XPC backoff (e.g. after system wake).
    static func resetBackoff() {
        backoffUntil = 0
    }

    /// Loads the checker and its dictionaries before the first keystroke needs them.
    static func warmUp() {
        resetBackoff()
        for lang in Lang.allCases { _ = accepts(lang == .ru ? "привет" : "hello", lang: lang) }
    }

    /// True when macOS considers `word` correctly spelled in `lang`. False when the
    /// language is not installed or the spell daemon stalled: then the bundled dictionaries alone decide.
    static func accepts(_ word: String, lang: Lang) -> Bool {
        guard Thread.isMainThread, !word.isEmpty else { return false }
        let cacheKey = "\(lang.rawValue):\(word)"
        if let cached = cache[cacheKey] { return cached }
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= backoffUntil else { return false }
        let checker = NSSpellChecker.shared
        if languageCodes == nil {
            let available = checker.availableLanguages
            var resolved: [Lang: String] = [:]
            for l in Lang.allCases {
                if let match = available.first(where: { $0 == l.rawValue })
                    ?? available.first(where: { $0.hasPrefix(l.rawValue + "_") }) {
                    resolved[l] = match
                }
            }
            languageCodes = resolved
        }
        guard let checkerLang = languageCodes?[lang] else { return false }
        let start = now
        let range = checker.checkSpelling(of: word, startingAt: 0, language: checkerLang,
                                          wrap: false, inSpellDocumentWithTag: 0, wordCount: nil)
        if ProcessInfo.processInfo.systemUptime - start > 0.05 {
            backoffUntil = ProcessInfo.processInfo.systemUptime + 30
        }
        let accepted = range.location == NSNotFound
        if cache.count >= maxCacheEntries { cache.removeAll(keepingCapacity: true) }
        cache[cacheKey] = accepted
        return accepted
    }
}
