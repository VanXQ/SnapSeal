import CanvasModel
import Darwin
import Foundation

public struct SensitiveTextMatch: Sendable, Equatable {
    public let ruleID: String
    public let label: String
    public let severity: RedactionSeverity
    public let range: Range<String.Index>
    public let matchedText: String

    public init(
        ruleID: String,
        label: String,
        severity: RedactionSeverity,
        range: Range<String.Index>,
        matchedText: String
    ) {
        self.ruleID = ruleID
        self.label = label
        self.severity = severity
        self.range = range
        self.matchedText = matchedText
    }
}

public enum SensitiveTextMatcher {
    private enum SpecificityTier: Int {
        case genericWrapper = 1
        case customRule = 2
        case specificBuiltIn = 3
    }

    private struct CandidateMatch {
        let match: SensitiveTextMatch
        let specificity: SpecificityTier
        let utf16Length: Int
    }

    private struct CompiledRegexRule: Sendable {
        let ruleID: String
        let label: String
        let severity: RedactionSeverity
        let specificity: SpecificityTier
        let captureGroup: Int
        let regex: NSRegularExpression
    }

    // MARK: - Precompiled Built-in Regexes

    private static func compile(_ pattern: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: [])
    }

    private static let directBuiltInRules: [CompiledRegexRule] = {
        let specs: [(String, String, RedactionSeverity, SpecificityTier, Int, String)] = [
            // High severity
            (
                "openai-api-key",
                "OpenAI Key",
                .high,
                .specificBuiltIn,
                0,
                #"(?<![A-Za-z0-9_-])(?i:sk-(?:proj-|svcacct-|live-|test-)?)[A-Za-z0-9_-]{20,}(?![A-Za-z0-9_-])"#
            ),
            (
                "github-token",
                "GitHub Token",
                .high,
                .specificBuiltIn,
                0,
                #"(?<![A-Za-z0-9_])(?:(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{22,})(?![A-Za-z0-9_])"#
            ),
            (
                "aws-access-key",
                "AWS Access Key",
                .high,
                .specificBuiltIn,
                0,
                #"(?<![A-Za-z0-9_])(?:AKIA|ASIA)[0-9A-Z]{16}(?![A-Za-z0-9_])"#
            ),
            (
                "google-api-key",
                "Google API Key",
                .high,
                .specificBuiltIn,
                0,
                #"(?<![A-Za-z0-9_-])AIza[0-9A-Za-z\-_]{35}(?![A-Za-z0-9_-])"#
            ),
            (
                "slack-token",
                "Slack Token",
                .high,
                .specificBuiltIn,
                0,
                #"(?<![A-Za-z0-9_-])xox[baprs]-[0-9A-Za-z-]{10,}(?![A-Za-z0-9_-])"#
            ),
            (
                "jwt-token",
                "JWT Token",
                .high,
                .specificBuiltIn,
                0,
                #"(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{6,}\.eyJ[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]{6,}(?![A-Za-z0-9_-])"#
            ),
            (
                "pem-private-key",
                "Private Key Header",
                .high,
                .specificBuiltIn,
                0,
                #"-----BEGIN [A-Z0-9 ]{0,40}PRIVATE KEY-----"#
            ),
            // Medium severity (direct regex without extra validator beyond allowlist)
            (
                "cn-mobile-phone",
                "Phone Number",
                .medium,
                .specificBuiltIn,
                1,
                #"(?<![0-9A-Za-z])(1[3-9]\d{9})(?![0-9A-Za-z])"#
            )
        ]

        return specs.compactMap { ruleID, label, severity, specificity, captureGroup, pattern in
            guard let regex = compile(pattern) else { return nil }
            return CompiledRegexRule(
                ruleID: ruleID,
                label: label,
                severity: severity,
                specificity: specificity,
                captureGroup: captureGroup,
                regex: regex
            )
        }
    }()

    private static let bearerRegex: NSRegularExpression? = compile(
        #"(?<![A-Za-z0-9_])(?i:Bearer)[ \t]+([A-Za-z0-9._~+/=-]{16,})"#
    )

    private static let kvSecretRegex: NSRegularExpression? = compile(
        #"(?:(?<![A-Za-z0-9_-])|(?<=[_-]))(?i:(password|passwd|pwd|secret|api_key|api-key|apikey|access_token|auth_token|private_key|client_secret|token))(?:["'`]?)[ \t]*[:=][ \t]*(?:"([^"\r\n]+)"|'([^'\r\n]+)'|`([^`\r\n]+)`|([!#$%(*+\-./0-9:<=>?@A-Z\[\\^_a-z{~]+))"#
    )

    private static let emailRegex: NSRegularExpression? = compile(
        #"(?<![A-Za-z0-9._%+-])([A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})(?![A-Za-z0-9_%+-]|\.[A-Za-z0-9])"#
    )

    private static let cnIDCardRegex: NSRegularExpression? = compile(
        #"(?<![0-9A-Za-z])([1-9]\d{5}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}[\dXx])(?![0-9A-Za-z])"#
    )

    private static let ipv4Regex: NSRegularExpression? = compile(
        #"(?<![0-9A-Za-z.])((?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?:\.(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3})(?![0-9A-Za-z]|\.[0-9A-Za-z])"#
    )

    private static let ipv6Regex: NSRegularExpression? = compile(
        #"(?<![0-9A-Za-z:])((?:[0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{0,4}(?:(?:\.(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3})?)(?![0-9A-Za-z:])"#
    )

    private static let macOSHomeUserRegex: NSRegularExpression? = compile(
        #"/Users/([A-Za-z0-9_-](?:[A-Za-z0-9._-]*[A-Za-z0-9_-])?)(?![A-Za-z0-9_-])"#
    )

    private static let placeholderExactValues: Set<String> = [
        "your_api_key", "your-api-key", "yourapikey",
        "your_token", "your-token", "yourtoken",
        "your_password", "your-password", "yourpassword",
        "your_secret", "your-secret", "yoursecret",
        "your_access_token", "your-access-token",
        "your_auth_token", "your-auth-token",
        "your_client_secret", "your-client-secret",
        "your_private_key", "your-private-key",
        "changeme", "change_me", "change-me",
        "placeholder", "example", "sample", "dummy",
        "example_token", "example-token",
        "example_key", "example-key",
        "example_secret", "example-secret",
        "example_password", "example-password",
        "null", "none", "nil", "true", "false", "undefined",
        "redacted", "masked", "hidden", "omitted",
        "todo", "tbd", "n/a", "empty", "replace_me", "replace-me",
        "bearer", "basic", "token"
    ]

    private static let excludedMacOSUsers: Set<String> = [
        "shared",
        "guest"
    ]

    // MARK: - Public API

    public static func matches(
        in text: String,
        config: RedactionConfig = .default
    ) -> [SensitiveTextMatch] {
        guard !text.isEmpty else { return [] }

        let fullNSRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let allowlist = config.effectiveAllowlist
        var candidates: [CandidateMatch] = []

        // 1. Direct built-in rules
        for rule in directBuiltInRules {
            let results = rule.regex.matches(in: text, options: [], range: fullNSRange)
            for result in results {
                let targetNSRange = rule.captureGroup < result.numberOfRanges
                    ? result.range(at: rule.captureGroup)
                    : result.range
                appendCandidate(
                    nsRange: targetNSRange,
                    in: text,
                    ruleID: rule.ruleID,
                    label: rule.label,
                    severity: rule.severity,
                    specificity: rule.specificity,
                    allowlist: allowlist,
                    into: &candidates
                )
            }
        }

        // 2. Bearer token (capture group 1 only + placeholder filter + trailing period trim)
        if let bearerRegex {
            for result in bearerRegex.matches(in: text, options: [], range: fullNSRange) {
                let groupRange = result.range(at: 1)
                guard groupRange.location != NSNotFound,
                      groupRange.length > 0,
                      var swiftRange = Range(groupRange, in: text) else {
                    continue
                }
                while swiftRange.lowerBound < swiftRange.upperBound,
                      text[text.index(before: swiftRange.upperBound)] == "." {
                    swiftRange = swiftRange.lowerBound..<text.index(before: swiftRange.upperBound)
                }
                let value = String(text[swiftRange])
                guard value.count >= 16,
                      Set(value.lowercased()).count > 1,
                      !isPlaceholderSecretValue(value),
                      !isAllowlisted(value, allowlist: allowlist) else {
                    continue
                }
                candidates.append(
                    CandidateMatch(
                        match: SensitiveTextMatch(
                            ruleID: "bearer-token",
                            label: "Bearer Token",
                            severity: .high,
                            range: swiftRange,
                            matchedText: value
                        ),
                        specificity: .genericWrapper,
                        utf16Length: text.utf16.distance(from: swiftRange.lowerBound, to: swiftRange.upperBound)
                    )
                )
            }
        }

        // 3. Key-value credential assignments (value only + length & placeholder filter)
        if let kvSecretRegex {
            for result in kvSecretRegex.matches(in: text, options: [], range: fullNSRange) {
                let keyNSRange = result.range(at: 1)
                guard keyNSRange.location != NSNotFound,
                      let keyRange = Range(keyNSRange, in: text) else {
                    continue
                }
                let keyLower = text[keyRange].lowercased()
                guard let matchedGroup = firstMatchedGroup(in: result, indices: 2...5),
                      var swiftRange = Range(matchedGroup.range, in: text) else {
                    continue
                }

                // For unquoted values (capture group 5), trim trailing sentence punctuation.
                if matchedGroup.index == 5 {
                    while swiftRange.lowerBound < swiftRange.upperBound {
                        let prev = text.index(before: swiftRange.upperBound)
                        let ch = text[prev]
                        if ch == "." || ch == ":" {
                            swiftRange = swiftRange.lowerBound..<prev
                        } else {
                            break
                        }
                    }
                }

                let value = String(text[swiftRange])
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                let minLength = (keyLower == "password" || keyLower == "passwd" || keyLower == "pwd") ? 4 : 6

                guard trimmed.count >= minLength,
                      !isPlaceholderSecretValue(trimmed),
                      !isAllowlisted(trimmed, allowlist: allowlist) else {
                    continue
                }

                candidates.append(
                    CandidateMatch(
                        match: SensitiveTextMatch(
                            ruleID: "kv-secret",
                            label: "Credential Assignment",
                            severity: .high,
                            range: swiftRange,
                            matchedText: value
                        ),
                        specificity: .genericWrapper,
                        utf16Length: text.utf16.distance(from: swiftRange.lowerBound, to: swiftRange.upperBound)
                    )
                )
            }
        }

        // 4. Email address (domain sanity + allowlist on full address and domain)
        if let emailRegex {
            for result in emailRegex.matches(in: text, options: [], range: fullNSRange) {
                let groupRange = result.range(at: 1)
                guard groupRange.location != NSNotFound,
                      let swiftRange = Range(groupRange, in: text) else {
                    continue
                }
                let email = String(text[swiftRange])
                guard isValidEmailDomain(email),
                      !isAllowlisted(email, allowlist: allowlist) else {
                    continue
                }
                candidates.append(
                    CandidateMatch(
                        match: SensitiveTextMatch(
                            ruleID: "email-address",
                            label: "Email",
                            severity: .medium,
                            range: swiftRange,
                            matchedText: email
                        ),
                        specificity: .specificBuiltIn,
                        utf16Length: groupRange.length
                    )
                )
            }
        }

        // 5. China ID card (GB 11643-1999 checksum + calendar date validation)
        if let cnIDCardRegex {
            for result in cnIDCardRegex.matches(in: text, options: [], range: fullNSRange) {
                let groupRange = result.range(at: 1)
                guard groupRange.location != NSNotFound,
                      let swiftRange = Range(groupRange, in: text) else {
                    continue
                }
                let candidate = String(text[swiftRange])
                guard isValidChineseIDCard(candidate),
                      !isAllowlisted(candidate, allowlist: allowlist) else {
                    continue
                }
                candidates.append(
                    CandidateMatch(
                        match: SensitiveTextMatch(
                            ruleID: "cn-id-card",
                            label: "ID Card",
                            severity: .medium,
                            range: swiftRange,
                            matchedText: candidate
                        ),
                        specificity: .specificBuiltIn,
                        utf16Length: groupRange.length
                    )
                )
            }
        }

        // 6. IPv4 address (exclude version prefixes + allowlist)
        if let ipv4Regex {
            for result in ipv4Regex.matches(in: text, options: [], range: fullNSRange) {
                let groupRange = result.range(at: 1)
                guard groupRange.location != NSNotFound,
                      let swiftRange = Range(groupRange, in: text) else {
                    continue
                }
                let candidate = String(text[swiftRange])
                guard !hasPrecedingVersionContext(in: text, before: swiftRange.lowerBound),
                      !isAllowlisted(candidate, allowlist: allowlist) else {
                    continue
                }
                candidates.append(
                    CandidateMatch(
                        match: SensitiveTextMatch(
                            ruleID: "ipv4-address",
                            label: "IPv4 Address",
                            severity: .medium,
                            range: swiftRange,
                            matchedText: candidate
                        ),
                        specificity: .specificBuiltIn,
                        utf16Length: groupRange.length
                    )
                )
            }
        }

        // 7. IPv6 address (inet_pton verification + exclude loopback/unspecified/C++ scope)
        if let ipv6Regex {
            for result in ipv6Regex.matches(in: text, options: [], range: fullNSRange) {
                let groupRange = result.range(at: 1)
                guard groupRange.location != NSNotFound,
                      let swiftRange = Range(groupRange, in: text) else {
                    continue
                }
                let candidate = String(text[swiftRange])
                guard isValidNonLocalIPv6(candidate),
                      !isAllowlisted(candidate, allowlist: allowlist) else {
                    continue
                }
                candidates.append(
                    CandidateMatch(
                        match: SensitiveTextMatch(
                            ruleID: "ipv6-address",
                            label: "IPv6 Address",
                            severity: .medium,
                            range: swiftRange,
                            matchedText: candidate
                        ),
                        specificity: .specificBuiltIn,
                        utf16Length: groupRange.length
                    )
                )
            }
        }

        // 8. macOS home directory username (capture group 1 only + exclude system folders)
        if let macOSHomeUserRegex {
            for result in macOSHomeUserRegex.matches(in: text, options: [], range: fullNSRange) {
                let groupRange = result.range(at: 1)
                guard groupRange.location != NSNotFound,
                      let swiftRange = Range(groupRange, in: text) else {
                    continue
                }
                let username = String(text[swiftRange])
                guard !isExcludedMacOSHomeUser(username, in: text, upperBound: swiftRange.upperBound),
                      !isAllowlisted(username, allowlist: allowlist) else {
                    continue
                }
                candidates.append(
                    CandidateMatch(
                        match: SensitiveTextMatch(
                            ruleID: "macos-home-user",
                            label: "macOS Username",
                            severity: .medium,
                            range: swiftRange,
                            matchedText: username
                        ),
                        specificity: .specificBuiltIn,
                        utf16Length: groupRange.length
                    )
                )
            }
        }

        // 9. User custom rules (literal & fail-open regex)
        for rule in config.customRules {
            guard !rule.pattern.isEmpty else { continue }

            if rule.isRegex {
                guard let regex = try? NSRegularExpression(pattern: rule.pattern, options: []) else {
                    continue
                }
                for result in regex.matches(in: text, options: [], range: fullNSRange) {
                    let targetNSRange: NSRange
                    if result.numberOfRanges > 1,
                       result.range(at: 1).location != NSNotFound,
                       result.range(at: 1).length > 0 {
                        targetNSRange = result.range(at: 1)
                    } else {
                        targetNSRange = result.range
                    }
                    appendCandidate(
                        nsRange: targetNSRange,
                        in: text,
                        ruleID: rule.id,
                        label: rule.label,
                        severity: rule.severity,
                        specificity: .customRule,
                        allowlist: allowlist,
                        into: &candidates
                    )
                }
            } else {
                var searchStart = text.startIndex
                while searchStart < text.endIndex,
                      let foundRange = text.range(
                          of: rule.pattern,
                          options: [.caseInsensitive],
                          range: searchStart..<text.endIndex
                      ) {
                    guard !foundRange.isEmpty else { break }
                    let matchedText = String(text[foundRange])
                    if !isAllowlisted(matchedText, allowlist: allowlist) {
                        candidates.append(
                            CandidateMatch(
                                match: SensitiveTextMatch(
                                    ruleID: rule.id,
                                    label: rule.label,
                                    severity: rule.severity,
                                    range: foundRange,
                                    matchedText: matchedText
                                ),
                                specificity: .customRule,
                                utf16Length: text.utf16.distance(from: foundRange.lowerBound, to: foundRange.upperBound)
                            )
                        )
                    }
                    searchStart = foundRange.upperBound
                }
            }
        }

        return deduplicateOverlaps(candidates)
    }

    public static func isValidChineseIDCard(_ candidate: String) -> Bool {
        let bytes = Array(candidate.utf8)
        guard bytes.count == 18 else { return false }

        // First digit must be 1..9
        guard bytes[0] >= UInt8(ascii: "1") && bytes[0] <= UInt8(ascii: "9") else {
            return false
        }

        // First 17 characters must be ASCII digits
        var digits: [Int] = []
        digits.reserveCapacity(17)
        for index in 0..<17 {
            let byte = bytes[index]
            guard byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") else {
                return false
            }
            digits.append(Int(byte - UInt8(ascii: "0")))
        }

        // Birth date validation (YYYYMMDD)
        let year = digits[6] * 1000 + digits[7] * 100 + digits[8] * 10 + digits[9]
        let month = digits[10] * 10 + digits[11]
        let day = digits[12] * 10 + digits[13]

        guard (1900...2099).contains(year),
              (1...12).contains(month),
              day >= 1 else {
            return false
        }

        let isLeapYear = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        let daysInMonth: [Int] = [31, isLeapYear ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard day <= daysInMonth[month - 1] else {
            return false
        }

        // GB 11643-1999 MOD 11-2 checksum
        let weights = [7, 9, 10, 5, 8, 4, 2, 1, 6, 3, 7, 9, 10, 5, 8, 4, 2]
        let checkTable: [UInt8] = [
            UInt8(ascii: "1"), UInt8(ascii: "0"), UInt8(ascii: "X"),
            UInt8(ascii: "9"), UInt8(ascii: "8"), UInt8(ascii: "7"),
            UInt8(ascii: "6"), UInt8(ascii: "5"), UInt8(ascii: "4"),
            UInt8(ascii: "3"), UInt8(ascii: "2")
        ]

        var sum = 0
        for index in 0..<17 {
            sum += digits[index] * weights[index]
        }

        let expectedByte = checkTable[sum % 11]
        let rawCheckByte = bytes[17]
        let normalizedCheckByte: UInt8 = rawCheckByte == UInt8(ascii: "x")
            ? UInt8(ascii: "X")
            : rawCheckByte

        return normalizedCheckByte == expectedByte
    }

    public static func isAllowlisted(_ value: String, allowlist: [String]) -> Bool {
        let normalizedValue = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedValue.isEmpty else { return false }

        let emailDomain: String?
        if let atIndex = normalizedValue.lastIndex(of: "@") {
            let domainStart = normalizedValue.index(after: atIndex)
            let domain = String(normalizedValue[domainStart...])
            emailDomain = domain.isEmpty ? nil : domain
        } else {
            emailDomain = nil
        }

        for rawEntry in allowlist {
            let entry = rawEntry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !entry.isEmpty else { continue }

            if matchesAllowlistEntry(normalizedValue, entry: entry) {
                return true
            }
            if let emailDomain {
                let domainEntry = entry.hasPrefix("@") ? String(entry.dropFirst()) : entry
                if !domainEntry.isEmpty, matchesAllowlistEntry(emailDomain, entry: domainEntry) {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - Private Helpers

    private static func matchesAllowlistEntry(_ value: String, entry: String) -> Bool {
        if value == entry {
            return true
        }
        if entry.hasSuffix("*") {
            let prefix = entry.dropLast()
            if !prefix.isEmpty && value.hasPrefix(prefix) {
                return true
            }
        }
        return false
    }

    private static func appendCandidate(
        nsRange: NSRange,
        in text: String,
        ruleID: String,
        label: String,
        severity: RedactionSeverity,
        specificity: SpecificityTier,
        allowlist: [String],
        into candidates: inout [CandidateMatch]
    ) {
        guard nsRange.location != NSNotFound,
              nsRange.length > 0,
              let swiftRange = Range(nsRange, in: text),
              !swiftRange.isEmpty else {
            return
        }
        let matchedText = String(text[swiftRange])
        guard !isAllowlisted(matchedText, allowlist: allowlist) else {
            return
        }
        candidates.append(
            CandidateMatch(
                match: SensitiveTextMatch(
                    ruleID: ruleID,
                    label: label,
                    severity: severity,
                    range: swiftRange,
                    matchedText: matchedText
                ),
                specificity: specificity,
                utf16Length: nsRange.length
            )
        )
    }

    private static func firstMatchedGroup(
        in result: NSTextCheckingResult,
        indices: ClosedRange<Int>
    ) -> (index: Int, range: NSRange)? {
        for index in indices where index < result.numberOfRanges {
            let range = result.range(at: index)
            if range.location != NSNotFound && range.length > 0 {
                return (index, range)
            }
        }
        return nil
    }

    private static func isPlaceholderSecretValue(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }

        // Template / angle-bracket placeholders: <...>, ${...}, {{...}}
        if (trimmed.hasPrefix("<") && trimmed.hasSuffix(">"))
            || trimmed.hasPrefix("${")
            || trimmed.hasPrefix("{{") {
            return true
        }

        // Must contain at least one letter or digit (rejects ****, ----, ....)
        guard trimmed.contains(where: { $0.isLetter || $0.isNumber }) else {
            return true
        }

        let lower = trimmed.lowercased()

        // Purely repeated placeholder characters like xxxx, XXXX-XXXX, 0000000000000000
        if lower.allSatisfy({ $0 == "x" || $0 == "*" || $0 == "-" || $0 == "_" || $0 == "." || $0 == "=" }) {
            return true
        }
        if Set(lower).count == 1, let first = lower.first, first == "0" || first == "x" || first == "*" {
            return true
        }

        if placeholderExactValues.contains(lower) {
            return true
        }

        if lower.hasPrefix("your_") || lower.hasPrefix("your-") {
            return true
        }

        if lower.contains("placeholder") || lower.contains("your_token") || lower.contains("your-token")
            || lower.contains("your_api_key") || lower.contains("your-api-key")
            || lower.contains("your_password") || lower.contains("your-password")
            || lower.contains("your_secret") || lower.contains("your-secret") {
            return true
        }

        return false
    }

    private static func isValidEmailDomain(_ email: String) -> Bool {
        guard let atIndex = email.lastIndex(of: "@") else { return false }
        let domain = email[email.index(after: atIndex)...]
        guard !domain.isEmpty,
              !domain.hasPrefix("."),
              !domain.hasSuffix("."),
              !domain.hasPrefix("-"),
              !domain.hasSuffix("-"),
              !domain.contains("..") else {
            return false
        }
        return true
    }

    private static func hasPrecedingVersionContext(in text: String, before startIndex: String.Index) -> Bool {
        // Walk backwards on the same line, skipping horizontal whitespace and optional separator (':', '=', '.')
        var cursor = startIndex
        var sawSeparatorOrSpace = false

        while cursor > text.startIndex {
            let prev = text.index(before: cursor)
            let ch = text[prev]
            if ch == " " || ch == "\t" {
                sawSeparatorOrSpace = true
                cursor = prev
            } else if ch == ":" || ch == "=" || ch == "." {
                sawSeparatorOrSpace = true
                cursor = prev
            } else {
                break
            }
        }

        guard sawSeparatorOrSpace, cursor > text.startIndex else {
            return false
        }

        let wordEnd = cursor
        while cursor > text.startIndex {
            let prev = text.index(before: cursor)
            let ch = text[prev]
            if ch.isASCII && ch.isLetter {
                cursor = prev
            } else {
                break
            }
        }

        guard cursor < wordEnd else { return false }
        let precedingWord = text[cursor..<wordEnd].lowercased()
        return precedingWord == "v" || precedingWord == "ver" || precedingWord == "version"
    }

    private static func isValidNonLocalIPv6(_ candidate: String) -> Bool {
        let colonCount = candidate.reduce(0) { $0 + ($1 == ":" ? 1 : 0) }
        guard colonCount >= 2 else { return false }

        // Reject C++/Rust hex-looking scope expressions like "a::b" or "dead::beef"
        // that have only "::" (2 colons) and no decimal digits.
        if colonCount == 2 && !candidate.contains(where: { $0.isASCII && $0.isNumber }) {
            return false
        }

        var address = in6_addr()
        let parseResult = candidate.withCString { cString in
            inet_pton(AF_INET6, cString, &address)
        }
        guard parseResult == 1 else { return false }

        let bytes: [UInt8] = withUnsafeBytes(of: &address) { Array($0) }
        guard bytes.count == 16 else { return false }

        // Exclude unspecified (:: / 0:0:0:0:0:0:0:0)
        if bytes.allSatisfy({ $0 == 0 }) {
            return false
        }

        // Exclude loopback (::1 / 0:0:0:0:0:0:0:1)
        if bytes.prefix(15).allSatisfy({ $0 == 0 }) && bytes[15] == 1 {
            return false
        }

        return true
    }

    private static func isExcludedMacOSHomeUser(
        _ username: String,
        in text: String,
        upperBound: String.Index
    ) -> Bool {
        let lower = username.lowercased()
        if excludedMacOSUsers.contains(lower) {
            return true
        }
        if lower == "deleted" {
            let suffix = text[upperBound...].prefix(7)
            if suffix.lowercased().hasPrefix(" users") {
                guard let afterUsersIndex = suffix.index(suffix.startIndex, offsetBy: 6, limitedBy: suffix.endIndex),
                      afterUsersIndex < suffix.endIndex else {
                    return true
                }
                let nextChar = suffix[afterUsersIndex]
                if nextChar == "/" || nextChar.isWhitespace || !nextChar.isLetter {
                    return true
                }
            }
        }
        return false
    }

    private static func severityRank(_ severity: RedactionSeverity) -> Int {
        switch severity {
        case .high: return 3
        case .medium: return 2
        case .user: return 1
        }
    }

    private static func deduplicateOverlaps(_ candidates: [CandidateMatch]) -> [SensitiveTextMatch] {
        guard candidates.count > 1 else {
            return candidates.map(\.match)
        }

        let prioritized = candidates.sorted { lhs, rhs in
            let lhsSeverity = severityRank(lhs.match.severity)
            let rhsSeverity = severityRank(rhs.match.severity)
            if lhsSeverity != rhsSeverity {
                return lhsSeverity > rhsSeverity
            }
            if lhs.specificity.rawValue != rhs.specificity.rawValue {
                return lhs.specificity.rawValue > rhs.specificity.rawValue
            }
            if lhs.utf16Length != rhs.utf16Length {
                return lhs.utf16Length > rhs.utf16Length
            }
            if lhs.match.range.lowerBound != rhs.match.range.lowerBound {
                return lhs.match.range.lowerBound < rhs.match.range.lowerBound
            }
            return lhs.match.ruleID < rhs.match.ruleID
        }

        var accepted: [SensitiveTextMatch] = []
        accepted.reserveCapacity(prioritized.count)

        for candidate in prioritized {
            let overlapsExisting = accepted.contains { existing in
                existing.range.overlaps(candidate.match.range)
            }
            if !overlapsExisting {
                accepted.append(candidate.match)
            }
        }

        accepted.sort { $0.range.lowerBound < $1.range.lowerBound }
        return accepted
    }
}
