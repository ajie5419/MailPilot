import Foundation

/// Pre-cleans email bodies before sending them to an LLM for translation:
/// - Prefers stripped HTML when `text/plain` is polluted with expanded tracking URLs
/// - Unwraps Markdown links to their visible label and removes raw URLs / tracking links
/// - Drops decorative divider lines and standalone newsletter/footer boilerplate
/// while keeping meaningful prose, numbers, dates, order IDs, and PrivacyMasker placeholders intact.
public enum TranslationTextCleaner {
    private static let markdownImageRegex = try? NSRegularExpression(
        pattern: #"!\[[^\]\n]{0,200}\]\(\s*(?:https?://|mailto:|cid:)[^)\s]+\s*\)"#,
        options: [.caseInsensitive]
    )
    private static let markdownLinkRegex = try? NSRegularExpression(
        pattern: #"\[([^\[\]\n]{1,200})\]\(\s*(?:https?://|mailto:)[^)\s]+\s*\)"#,
        options: [.caseInsensitive]
    )
    private static let angleBracketURLRegex = try? NSRegularExpression(
        pattern: #"<\s*(?:https?://|mailto:|www\.)[^>\s]+\s*>"#,
        options: [.caseInsensitive]
    )
    private static let parenURLRegex = try? NSRegularExpression(
        pattern: #"[（(]\s*(?:https?://|mailto:|www\.)[^)）\s]+\s*[)）]"#,
        options: [.caseInsensitive]
    )
    private static let squareBracketURLRegex = try? NSRegularExpression(
        pattern: #"\[\s*(?:https?://|mailto:|www\.)[^\]\s]+\s*\]"#,
        options: [.caseInsensitive]
    )
    private static let bareURLRegex = try? NSRegularExpression(
        pattern: #"(?:https?://|mailto:|(?<![A-Za-z0-9@._-])www\.)[^\s<>"'()\[\]{}（）【】《》]+"#,
        options: [.caseInsensitive]
    )
    private static let multiSpaceRegex = try? NSRegularExpression(
        pattern: #"[ \t]{2,}"#
    )
    private static let emptyWrapperRegex = try? NSRegularExpression(
        pattern: #"(?:\(\s*\)|（\s*）|\[\s*\]|<\s*>)"#
    )
    private static let dividerLineRegex = try? NSRegularExpression(
        pattern: #"^(?:--|[\s\-_=*~·•|—─━═+:#/\\]{3,})$"#
    )
    private static let punctuationOnlyLineRegex = try? NSRegularExpression(
        pattern: #"^[\s\p{P}\p{S}]+$"#
    )
    private static let danglingURLLabelRegex = try? NSRegularExpression(
        pattern: #"^(?:(?:view|open|see|check|read|show)\s+(?:results?|details?|more|logs?|run|workflow|build|issue|pr|pull\s+request|thread|comment|invoice|order|receipt|message|online|in\s+browser|on\s+github)|(?:more\s+(?:info|details)|details?|results?|link|url|website|source|learn\s+more|read\s+more|track\s+(?:order|package|shipment)|reply\s+to\s+this\s+email\s+directly\s+or\s+view\s+it\s+on\s+github)|(?:查看|打开|前往)(?:结果|详情|日志|链接|原文|订单|账单|发票|更多)|(?:详情|结果|链接|网址|原文链接|了解更多))$"#,
        options: [.caseInsensitive]
    )
    private static let boilerplateLineRegexes: [NSRegularExpression] = [
        // "View in browser" / "Open online" banners
        #"^(?:view|open|read)\s+(?:this\s+)?(?:email|message|newsletter)?\s*(?:in\s+(?:your\s+)?(?:web\s+)?browser|online)\b.*$"#,
        #"^(?:having\s+trouble\s+viewing|can'?t\s+(?:see|read)\s+this\s+email)\b.*$"#,
        #"^(?:如(?:果)?无法正常(?:查看|显示)|在浏览器中查看|点击在网页中查看).*$"#,
        // Standalone unsubscribe / preferences / notification settings / legal / copyright lines
        #"^(?:click\s+here\s+to\s+)?(?:unsubscribe|opt[\s-]?out|manage\s+(?:your\s+)?(?:email\s+)?preferences|update\s+(?:your\s+)?preferences)(?:\s+from\s+this\s+list)?\.?$"#,
        #"^(?:manage|update|change)\s+(?:your\s+)?(?:[A-Za-z0-9._-]+\s+){0,4}(?:notification|email|subscription)s?(?:\s+settings|\s+preferences)?\b.*$"#,
        #"^(?:退订|取消订阅|退订此邮件|管理邮件偏好|不再接收此类邮件)[。！!]?$"#,
        #"^(?:管理|更改|修改)(?:您的|你的)?[^\n]{0,24}(?:通知|订阅|邮件偏好).*$"#,
        #"^(?:©|copyright\s*(?:©)?)\s*\d{4}\b.*$"#,
        #"^all\s+rights\s+reserved\.?$"#,
        #"^(?:you\s+(?:are\s+receiving|received)\s+this(?:\s+(?:email|message|notification))?\s+because)\b.*$"#,
        #"^(?:this\s+(?:is\s+an\s+)?automated\s+(?:email|message)|please\s+do\s+not\s+reply\s+to\s+this\s+(?:email|message)).*$"#,
        #"^(?:此邮件由系统自动发送|请勿直接回复此邮件|您收到此邮件是因为).*$"#,
        #"^(?:sent\s+to\s+(?:\[EMAIL\]|\S+@\S+)|follow\s+us\s+on\b).*$"#
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    private static let footerNavTokens: Set<String> = [
        "unsubscribe", "opt out", "opt-out", "manage preferences", "email preferences", "preferences",
        "privacy", "privacy policy", "terms", "terms of service", "terms of use", "legal",
        "help", "help center", "support", "contact us", "contact", "faq",
        "view in browser", "view online", "web version", "forward", "share",
        "twitter", "x", "facebook", "instagram", "linkedin", "youtube", "github", "discord",
        "退订", "取消订阅", "隐私政策", "隐私条款", "服务条款", "使用条款", "帮助中心", "联系我们", "在浏览器中查看"
    ]

    private static let invisibleScalars: Set<Unicode.Scalar> = [
        "\u{200A}", "\u{200B}", "\u{200C}", "\u{200D}", "\u{FEFF}", "\u{00AD}", "\u{034F}"
    ]

    /// Chooses the cleanest text source for translation and strips URLs/boilerplate noise.
    /// Never modifies stored email text; falls back safely to original text if cleaning empties it.
    public static func prepareForTranslation(plainText: String, rawHTML: String?) -> String {
        let candidate = selectSourceText(plainText: plainText, rawHTML: rawHTML)
        let cleaned = clean(candidate)
        if !cleaned.isEmpty {
            return cleaned
        }
        let fallbackPlain = clean(plainText)
        if !fallbackPlain.isEmpty {
            return fallbackPlain
        }
        return plainText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strips Markdown/raw URLs, decorative dividers, and standalone newsletter/footer boilerplate.
    public static func clean(_ text: String) -> String {
        var result = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if result.unicodeScalars.contains(where: { invisibleScalars.contains($0) }) {
            result = String(result.unicodeScalars.filter { !invisibleScalars.contains($0) })
        }

        let rawLines = result.components(separatedBy: "\n")
        var keptLines: [String] = []
        keptLines.reserveCapacity(rawLines.count)
        var emptyRun = 0

        for rawLine in rawLines {
            var line = replacing(markdownImageRegex, in: rawLine, with: "")
            line = replacing(markdownLinkRegex, in: line, with: "$1")
            let beforeURLStrip = line
            line = replacing(angleBracketURLRegex, in: line, with: "")
            line = replacing(parenURLRegex, in: line, with: "")
            line = replacing(squareBracketURLRegex, in: line, with: "")
            line = stripBareURLs(in: line)
            let strippedRawURL = line != beforeURLStrip
            line = replacing(emptyWrapperRegex, in: line, with: "")

            line = replacing(multiSpaceRegex, in: line, with: " ")
                .trimmingCharacters(in: .whitespaces)
            line = trimOrphanTrailingSeparator(line)

            if line.isEmpty {
                emptyRun += 1
                if emptyRun <= 1 && !keptLines.isEmpty {
                    keptLines.append("")
                }
                continue
            }
            if strippedRawURL && isDanglingURLLabelLine(line) {
                continue
            }
            if isNoiseLine(line) {
                continue
            }
            emptyRun = 0
            keptLines.append(line)
        }

        while keptLines.last == "" {
            keptLines.removeLast()
        }
        return keptLines.joined(separator: "\n")
    }

    private static func selectSourceText(plainText: String, rawHTML: String?) -> String {
        let trimmedPlain = plainText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rawHTML, !rawHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return trimmedPlain
        }
        if trimmedPlain.isEmpty {
            return EmlxParser.stripHTML(rawHTML)
        }

        let plainStats = urlStats(in: trimmedPlain)
        let nonWhitespaceChars = trimmedPlain.unicodeScalars.reduce(0) { count, scalar in
            CharacterSet.whitespacesAndNewlines.contains(scalar) ? count : count + 1
        }
        let urlRatio = nonWhitespaceChars > 0 ? Double(plainStats.totalChars) / Double(nonWhitespaceChars) : 0

        // Marketing/notification `text/plain` alternatives often expand every HTML button into a 200+ char tracking URL.
        // Stripping HTML tags naturally retains only visible button/body copy without those tracking `href` values.
        guard plainStats.totalChars >= 120 && (urlRatio >= 0.20 || plainStats.count >= 3) else {
            return trimmedPlain
        }
        let strippedHTML = EmlxParser.stripHTML(rawHTML)
        guard !strippedHTML.isEmpty else {
            return trimmedPlain
        }
        let htmlStats = urlStats(in: strippedHTML)
        if htmlStats.totalChars < plainStats.totalChars {
            return strippedHTML
        }
        return trimmedPlain
    }

    private static func urlStats(in text: String) -> (count: Int, totalChars: Int) {
        guard let regex = bareURLRegex else { return (0, 0) }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        var total = 0
        for match in matches {
            total += match.range.length
        }
        return (matches.count, total)
    }

    private static func stripBareURLs(in text: String) -> String {
        guard let regex = bareURLRegex else { return text }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }

        let trailingPunctuation = CharacterSet(charactersIn: ".,;:!?。，；：！？")
        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            var range = match.range
            while range.length > 0 {
                let lastCodeUnit = nsText.character(at: range.location + range.length - 1)
                if let scalar = Unicode.Scalar(lastCodeUnit), trailingPunctuation.contains(scalar) {
                    range.length -= 1
                } else {
                    break
                }
            }
            if range.length > 0 {
                mutable.replaceCharacters(in: range, with: "")
            }
        }
        return mutable as String
    }

    private static func trimOrphanTrailingSeparator(_ line: String) -> String {
        var result = line
        // Clean dangling space before punctuation left behind after inline URL stripping, e.g. "See . Thanks"
        result = result
            .replacingOccurrences(of: " ,", with: ",")
            .replacingOccurrences(of: " .", with: ".")
            .replacingOccurrences(of: " ;", with: ";")
            .replacingOccurrences(of: " !", with: "!")
            .replacingOccurrences(of: " ?", with: "?")
        // If stripping a URL left a trailing bare colon like "View in browser:", keep text clean for boilerplate check.
        return result.trimmingCharacters(in: .whitespaces)
    }

    /// Drops recognized link-navigation labels left dangling with a trailing colon after their URL was stripped
    /// (e.g. `"View results: https://..."` -> `"View results:"`), while preserving explanatory clauses
    /// (e.g. `"For details on the failure, see: https://..."`) and non-URL headers like `"Jobs:"`.
    private static func isDanglingURLLabelLine(_ line: String) -> Bool {
        guard line.count <= 80, line.hasSuffix(":") || line.hasSuffix("：") else {
            return false
        }
        let label = String(line.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return true }
        return matches(danglingURLLabelRegex, in: label)
    }

    private static func isNoiseLine(_ line: String) -> Bool {
        if matches(dividerLineRegex, in: line) || matches(punctuationOnlyLineRegex, in: line) {
            return true
        }
        // Only apply footer/boilerplate heuristics to short standalone lines to avoid dropping real paragraphs.
        guard line.count <= 140 else { return false }

        let normalizedForBoilerplate = line
            .trimmingCharacters(in: CharacterSet(charactersIn: ":：|·•-— "))
        if normalizedForBoilerplate.isEmpty {
            return true
        }
        for regex in boilerplateLineRegexes where matches(regex, in: normalizedForBoilerplate) {
            return true
        }
        if isFooterNavBarLine(normalizedForBoilerplate) {
            return true
        }
        return false
    }

    private static func isFooterNavBarLine(_ line: String) -> Bool {
        let separators = CharacterSet(charactersIn: "|·•/•,，")
        let parts = line
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return false }
        return parts.allSatisfy { footerNavTokens.contains($0) }
    }

    private static func replacing(_ regex: NSRegularExpression?, in text: String, with template: String) -> String {
        guard let regex else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    private static func matches(_ regex: NSRegularExpression?, in text: String) -> Bool {
        guard let regex else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }
}
