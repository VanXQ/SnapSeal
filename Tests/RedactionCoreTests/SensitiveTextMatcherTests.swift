import CanvasModel
import Foundation
import Testing
@testable import RedactionCore

// MARK: - Helpers

private func assertRangesValid(_ matches: [SensitiveTextMatch], in text: String) {
    for index in matches.indices {
        let match = matches[index]
        #expect(String(text[match.range]) == match.matchedText)
        #expect(!match.matchedText.isEmpty)
        if index > 0 {
            let previous = matches[index - 1]
            #expect(previous.range.upperBound <= match.range.lowerBound)
        }
    }
}

/// Computes a valid GB 11643-1999 check digit for a 17-digit Chinese ID prefix.
private func makeChineseID(prefix17: String) -> String {
    let weights = [7, 9, 10, 5, 8, 4, 2, 1, 6, 3, 7, 9, 10, 5, 8, 4, 2]
    let checkChars = ["1", "0", "X", "9", "8", "7", "6", "5", "4", "3", "2"]
    let digits = prefix17.compactMap { $0.wholeNumberValue }
    precondition(digits.count == 17)
    let sum = zip(digits, weights).reduce(0) { $0 + $1.0 * $1.1 }
    return prefix17 + checkChars[sum % 11]
}

// MARK: - High Severity Rules

@Test func detectsOpenAIAPIKeysAndRejectsBoundaries() {
    let text = """
    OPENAI_KEY \("sk-")proj-abc123def456ghi789jkl012
    svc: \("sk-")svcacct-1234567890abcdefghij
    live: \("sk-")live-1234567890abcdefghij
    test: \("sk-")test-1234567890abcdefghij
    legacy: \("sk-")1234567890abcdefghij
    negatives: di\("sk-")1234567890abcdefghij sk-short123 my_\("sk-")1234567890abcdefghij
    """

    let matches = SensitiveTextMatcher.matches(in: text)
    assertRangesValid(matches, in: text)

    #expect(matches.map(\.ruleID) == Array(repeating: "openai-api-key", count: 5))
    #expect(matches.allSatisfy { $0.severity == .high && $0.label == "OpenAI Key" })
    #expect(matches.map(\.matchedText) == [
        "\("sk-")proj-abc123def456ghi789jkl012",
        "\("sk-")svcacct-1234567890abcdefghij",
        "\("sk-")live-1234567890abcdefghij",
        "\("sk-")test-1234567890abcdefghij",
        "\("sk-")1234567890abcdefghij"
    ])
}

@Test func detectsUppercaseAndMixedCaseOpenAIKeyPrefixesFromOCRMisreads() {
    let text = """
    OCR1: \("SK-")proj-abc123def456ghi789jkl012
    OCR2: \("Sk-")PROJ-1234567890abcdefghij
    OCR3: \("SK-")1234567890abcdefghij
    negatives: di\("SK-")1234567890abcdefghij \("SK-")short123
    """

    let matches = SensitiveTextMatcher.matches(in: text)
    assertRangesValid(matches, in: text)

    #expect(matches.map(\.ruleID) == Array(repeating: "openai-api-key", count: 3))
    #expect(matches.allSatisfy { $0.severity == .high && $0.label == "OpenAI Key" })
    #expect(matches.map(\.matchedText) == [
        "\("SK-")proj-abc123def456ghi789jkl012",
        "\("Sk-")PROJ-1234567890abcdefghij",
        "\("SK-")1234567890abcdefghij"
    ])
}

@Test func detectsGitHubTokensAcrossAllPrefixes() {
    let text = """
    \("ghp_")1234567890abcdefghij1234
    \("gho_")aBcDeFgH1234567890abcd
    \("ghu_")1234567890abcdefghij
    \("ghs_")1234567890abcdefghij
    \("ghr_")1234567890abcdefghij
    \("github_pat_")11ABCDEF0123456789_abcdef
    negatives: my_\("ghp_")1234567890abcdefghij ghp_short123
    """

    let matches = SensitiveTextMatcher.matches(in: text)
    assertRangesValid(matches, in: text)

    #expect(matches.count == 6)
    #expect(matches.allSatisfy { $0.ruleID == "github-token" && $0.severity == .high })
    #expect(matches.map(\.matchedText) == [
        "\("ghp_")1234567890abcdefghij1234",
        "\("gho_")aBcDeFgH1234567890abcd",
        "\("ghu_")1234567890abcdefghij",
        "\("ghs_")1234567890abcdefghij",
        "\("ghr_")1234567890abcdefghij",
        "\("github_pat_")11ABCDEF0123456789_abcdef"
    ])
}

@Test func detectsAWSAccessKeys() {
    let text = "prod \("AKIA")IOSFODNN7EXAMPLE sts \("ASIA")1234567890ABCDEF bad akia1234567890abcdef AKIA12345 \("AKIA")1234567890ABCDEFG"
    let matches = SensitiveTextMatcher.matches(in: text)
    assertRangesValid(matches, in: text)

    #expect(matches.map(\.ruleID) == ["aws-access-key", "aws-access-key"])
    #expect(matches.map(\.matchedText) == ["\("AKIA")IOSFODNN7EXAMPLE", "\("ASIA")1234567890ABCDEF"])
    #expect(matches.allSatisfy { $0.severity == .high })
}

@Test func detectsGoogleAPIKeys() {
    let validKey = "\("AIza")SyD-9xK2m4p7q1z8_0123456789abcdefgh" // 4 + 35 = 39 chars
    let trailingHyphenKey = "\("AIza")SyD9xK2m4p7q1z80123456789abcdefghi-" // 4 + 35 = 39 chars ending in '-'
    let text = "key1=\(validKey) key2=\(trailingHyphenKey) short=\("AIza")SyD12345"

    let matches = SensitiveTextMatcher.matches(in: text)
    assertRangesValid(matches, in: text)

    #expect(matches.map(\.ruleID) == ["google-api-key", "google-api-key"])
    #expect(matches.map(\.matchedText) == [validKey, trailingHyphenKey])
    #expect(matches.allSatisfy { $0.severity == .high })
}

@Test func detectsSlackTokens() {
    let text = [["xoxb", "1234567890", "abcdef"].joined(separator: "-"), ["xoxp", "9999999999", "xyz123"].joined(separator: "-"), ["xoxa", "1234567890ab"].joined(separator: "-"), ["xoxr", "1234567890ab"].joined(separator: "-"), ["xoxs", "1234567890ab"].joined(separator: "-"), "xoxb-short"].joined(separator: " ")
    let matches = SensitiveTextMatcher.matches(in: text)
    assertRangesValid(matches, in: text)

    #expect(matches.count == 5)
    #expect(matches.allSatisfy { $0.ruleID == "slack-token" && $0.severity == .high })
}

@Test func detectsJWTTokens() {
    let jwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U"
    let text = "cookie \(jwt) notJwt eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTYifQ"
    let matches = SensitiveTextMatcher.matches(in: text)
    assertRangesValid(matches, in: text)

    #expect(matches.count == 1)
    #expect(matches[0].ruleID == "jwt-token")
    #expect(matches[0].severity == .high)
    #expect(matches[0].matchedText == jwt)
}

@Test func detectsBearerTokenSubstringsOnlyAndSuppressesPlaceholders() {
    let text = """
    Authorization: Bearer OpaqueTok_9a8b7c6d5e4f3g2h
    header: bearer AbCdEfGhIjKlMnOpQrStUvWx.
    bad1: Authorization: Bearer <your_token_here_12345>
    bad2: Authorization: Bearer xxxxxxxxxxxxxxxxxxxx
    bad3: Authorization: Bearer your_token_1234567890
    bad4: Authorization: Bearer placeholder_secret_token
    bad5: Authorization: Bearer ****************
    bad6: Authorization: Bearer short123
    """

    let matches = SensitiveTextMatcher.matches(in: text)
    assertRangesValid(matches, in: text)

    #expect(matches.count == 2)
    #expect(matches.allSatisfy { $0.ruleID == "bearer-token" && $0.severity == .high })
    #expect(matches.map(\.matchedText) == [
        "OpaqueTok_9a8b7c6d5e4f3g2h",
        "AbCdEfGhIjKlMnOpQrStUvWx"
    ])
    // Confirm prefix "Authorization: Bearer " is preserved and never included in match range.
    #expect(!matches[0].matchedText.contains("Bearer"))
}

@Test func detectsPEMPrivateKeyHeadersOnly() {
    let text = """
    -----BEGIN PRIVATE KEY-----
    -----BEGIN RSA PRIVATE KEY-----
    -----BEGIN EC PRIVATE KEY-----
    -----BEGIN OPENSSH PRIVATE KEY-----
    -----BEGIN PUBLIC KEY-----
    -----BEGIN CERTIFICATE-----
    """

    let matches = SensitiveTextMatcher.matches(in: text)
    assertRangesValid(matches, in: text)

    #expect(matches.count == 4)
    #expect(matches.allSatisfy { $0.ruleID == "pem-private-key" && $0.severity == .high })
    #expect(matches.map(\.matchedText) == [
        "-----BEGIN PRIVATE KEY-----",
        "-----BEGIN RSA PRIVATE KEY-----",
        "-----BEGIN EC PRIVATE KEY-----",
        "-----BEGIN OPENSSH PRIVATE KEY-----"
    ])
}

@Test func detectsKVSecretValuesOnlyAndSuppressesPlaceholders() {
    let positiveText = """
    password=MyS3cr3tPass!
    passwd: supersecret99
    pwd=9876
    api_key="k9x2m4p7q1z8"
    "client_secret": "s3cr3tVal99"
    token=abc123def456
    DB_PASSWORD='Tricky&Pass#1'
    https://api.corp.io/v1?access_token=tok987654321&limit=10
    """

    let matches = SensitiveTextMatcher.matches(in: positiveText)
    assertRangesValid(matches, in: positiveText)

    #expect(matches.allSatisfy { $0.ruleID == "kv-secret" && $0.severity == .high })
    #expect(matches.map(\.matchedText) == [
        "MyS3cr3tPass!",
        "supersecret99",
        "9876",
        "k9x2m4p7q1z8",
        "s3cr3tVal99",
        "abc123def456",
        "Tricky&Pass#1",
        "tok987654321"
    ])

    let negativeText = """
    password=123
    api_key=12345
    password=<your_password>
    api_key="<your_api_key>"
    secret=${ENV_SECRET}
    token="{{api_token}}"
    password=changeme
    api_key=your_api_key
    token=your_token
    token=placeholder
    token=example
    token=null
    token=none
    token=true
    token=false
    token=undefined
    secret=redacted
    password=********
    token=xxxxxxxx
    password=....
    max_tokens=12345678
    password:
    username: alice
    """

    let negativeMatches = SensitiveTextMatcher.matches(in: negativeText)
    #expect(negativeMatches.isEmpty)
}

// MARK: - Medium Severity Rules

@Test func detectsEmailsAndRespectsDomainAndExactAllowlist() {
    let text = "Contacts: alice.smith+dev@company.org, bob@example.com, CAROL@EXAMPLE.COM, dave@notexample.com"

    let defaultMatches = SensitiveTextMatcher.matches(in: text)
    assertRangesValid(defaultMatches, in: text)

    #expect(defaultMatches.map(\.ruleID) == ["email-address", "email-address"])
    #expect(defaultMatches.allSatisfy { $0.severity == .medium })
    #expect(defaultMatches.map(\.matchedText) == [
        "alice.smith+dev@company.org",
        "dave@notexample.com"
    ])

    let customConfig = RedactionConfig(allowlist: ["company.org", "dave@notexample.com"])
    let suppressedMatches = SensitiveTextMatcher.matches(in: text, config: customConfig)
    #expect(suppressedMatches.isEmpty)
}

@Test func detectsChinaMobileNumbersWithStrictBoundaries() {
    let text = """
    联系人手机号：13812345678（工作），备用 +86-18600112233 / +86 19988776655
    order=1381234567812345
    tooLong=138123456789
    tooShort=1381234567
    invalidPrefix=12812345678
    hexA=a13812345678
    hexB=13812345678f
    """

    let matches = SensitiveTextMatcher.matches(in: text)
    assertRangesValid(matches, in: text)

    #expect(matches.map(\.ruleID) == ["cn-mobile-phone", "cn-mobile-phone", "cn-mobile-phone"])
    #expect(matches.allSatisfy { $0.severity == .medium })
    #expect(matches.map(\.matchedText) == [
        "13812345678",
        "18600112233",
        "19988776655"
    ])
}

@Test func validatesChineseIDCardChecksumAndCalendarDates() {
    let validWithUpperX = "11010519491231002X"
    let validWithLowerX = "11010519491231002x"
    let validNumeric = "440308199901101512"
    let validLeapYear = makeChineseID(prefix17: "11010520000229001")

    let invalidChecksum = "110105194912310021"
    let invalidFeb30 = makeChineseID(prefix17: "11010519990230001")
    let invalidApr31 = makeChineseID(prefix17: "11010519990431001")
    let invalidNonLeapFeb29 = makeChineseID(prefix17: "11010519990229001")

    #expect(SensitiveTextMatcher.isValidChineseIDCard(validWithUpperX))
    #expect(SensitiveTextMatcher.isValidChineseIDCard(validWithLowerX))
    #expect(SensitiveTextMatcher.isValidChineseIDCard(validNumeric))
    #expect(SensitiveTextMatcher.isValidChineseIDCard(validLeapYear))

    #expect(!SensitiveTextMatcher.isValidChineseIDCard(invalidChecksum))
    #expect(!SensitiveTextMatcher.isValidChineseIDCard(invalidFeb30))
    #expect(!SensitiveTextMatcher.isValidChineseIDCard(invalidApr31))
    #expect(!SensitiveTextMatcher.isValidChineseIDCard(invalidNonLeapFeb29))
    #expect(!SensitiveTextMatcher.isValidChineseIDCard("11010519491231002"))
    #expect(!SensitiveTextMatcher.isValidChineseIDCard("01010519491231002X"))

    let text = """
    身份证号：\(validWithUpperX)，配偶：\(validWithLowerX)，档案：\(validNumeric)，闰年：\(validLeapYear)
    badChecksum=\(invalidChecksum) badFeb30=\(invalidFeb30) badApr31=\(invalidApr31) badLeap=\(invalidNonLeapFeb29)
    """

    let matches = SensitiveTextMatcher.matches(in: text)
    assertRangesValid(matches, in: text)

    #expect(matches.map(\.ruleID) == Array(repeating: "cn-id-card", count: 4))
    #expect(matches.allSatisfy { $0.severity == .medium })
    #expect(matches.map(\.matchedText) == [
        validWithUpperX,
        validWithLowerX,
        validNumeric,
        validLeapYear
    ])
}

@Test func detectsIPv4AndSuppressesVersionsAndAllowlist() {
    let text = """
    ssh 10.0.1.25
    gateway 192.168.1.42:8080
    public 192.0.20.1
    allowlisted: 127.0.0.1 0.0.0.0 192.0.2.55 192.0.2.1
    versions: v1.2.3.4 V1.2.3.4 version 1.2.3.4 Version: 1.2.3.4 ver 2.4.1.0 ver. 2.4.1.0 v 3.1.4.1
    invalid: 999.1.2.3 256.0.0.1 1.2.3.4.5
    """

    let matches = SensitiveTextMatcher.matches(in: text)
    assertRangesValid(matches, in: text)

    #expect(matches.map(\.ruleID) == ["ipv4-address", "ipv4-address", "ipv4-address"])
    #expect(matches.allSatisfy { $0.severity == .medium })
    #expect(matches.map(\.matchedText) == [
        "10.0.1.25",
        "192.168.1.42",
        "192.0.20.1"
    ])
}

@Test func detectsIPv6AndRejectsTimestampsLoopbackAndMalformedHex() {
    let text = """
    full 2001:0db8:85a3:0000:0000:8a2e:0370:7334
    linkLocal fe80::1ff:fe23:4567:890a
    url https://[2001:db8::8a2e:370:7334]:8443/api
    time 12:34:56 and 23:59:59
    mac aa:bb:cc:dd:ee:ff
    cpp std::vector a::b dead::beef
    loopback ::1 0:0:0:0:0:0:0:1
    unspecified :: 0:0:0:0:0:0:0:0
    malformed fe80::1::2
    """

    let matches = SensitiveTextMatcher.matches(in: text)
    assertRangesValid(matches, in: text)

    #expect(matches.map(\.ruleID) == ["ipv6-address", "ipv6-address", "ipv6-address"])
    #expect(matches.allSatisfy { $0.severity == .medium })
    #expect(matches.map(\.matchedText) == [
        "2001:0db8:85a3:0000:0000:8a2e:0370:7334",
        "fe80::1ff:fe23:4567:890a",
        "2001:db8::8a2e:370:7334"
    ])
}

@Test func detectsMacOSHomeUsernamesOnlyAndExcludesSystemFolders() {
    let text = """
    /Users/dev_user/Desktop/screenshot.png
    /Users/alice.smith/Documents/report.pdf
    home is /Users/bob
    system: /Users/Shared/data /Users/Guest/Desktop /Users/Deleted Users/old /Users/shared/tmp
    api: GET /users/charlie/profile
    """

    let matches = SensitiveTextMatcher.matches(in: text)
    assertRangesValid(matches, in: text)

    #expect(matches.map(\.ruleID) == ["macos-home-user", "macos-home-user", "macos-home-user"])
    #expect(matches.allSatisfy { $0.severity == .medium })
    #expect(matches.map(\.matchedText) == ["dev_user", "alice.smith", "bob"])

    // Verify "/Users/" prefix and trailing paths remain outside match ranges.
    for match in matches {
        #expect(!match.matchedText.contains("/"))
    }
}

// MARK: - User Custom Rules & Allowlist

@Test func appliesCustomLiteralAndRegexRulesFailOpen() {
    let config = RedactionConfig(
        allowlist: ["ALLOWED_CODE"],
        customRules: [
            CustomRedactionRule(
                id: "cn-word",
                label: "内部代号",
                pattern: "示例敏感词",
                severity: .user,
                isRegex: false
            ),
            CustomRedactionRule(
                id: "literal-ci",
                label: "Code Name",
                pattern: "ProjectAurora",
                severity: .medium,
                isRegex: false
            ),
            CustomRedactionRule(
                id: "regex-full",
                label: "Tailscale Host",
                pattern: #"\bmy-nas\.tail[a-z0-9]+\.ts\.net\b"#,
                severity: .medium,
                isRegex: true
            ),
            CustomRedactionRule(
                id: "regex-group1",
                label: "Ticket ID",
                pattern: #"Ticket:\s*([A-Z]{2,5}-\d{4})"#,
                severity: .user,
                isRegex: true
            ),
            CustomRedactionRule(
                id: "broken-regex",
                label: "Broken",
                pattern: "[unclosed(",
                severity: .high,
                isRegex: true
            ),
            CustomRedactionRule(
                id: "allowlisted-custom",
                label: "Allowlisted",
                pattern: "ALLOWED_CODE",
                severity: .high,
                isRegex: false
            )
        ]
    )

    let text = """
    包含示例敏感词和第二个示例敏感词。
    Codename projectaurora and PROJECTAURORA.
    NAS: my-nas.tail9a2b.ts.net
    Ticket: SEC-4092
    Ignore ALLOWED_CODE
    """

    let matches = SensitiveTextMatcher.matches(in: text, config: config)
    assertRangesValid(matches, in: text)

    #expect(matches.map(\.ruleID) == [
        "cn-word",
        "cn-word",
        "literal-ci",
        "literal-ci",
        "regex-full",
        "regex-group1"
    ])
    #expect(matches.map(\.matchedText) == [
        "示例敏感词",
        "示例敏感词",
        "projectaurora",
        "PROJECTAURORA",
        "my-nas.tail9a2b.ts.net",
        "SEC-4092"
    ])
    #expect(matches.map(\.severity) == [.user, .user, .medium, .medium, .medium, .user])
}

@Test func allowlistSupportsExactWildcardAndEmailDomain() {
    let allowlist = ["127.0.0.1", "localhost", "example.com", "192.0.2.*", "internal.corp"]

    #expect(SensitiveTextMatcher.isAllowlisted("127.0.0.1", allowlist: allowlist))
    #expect(SensitiveTextMatcher.isAllowlisted("LOCALHOST", allowlist: allowlist))
    #expect(SensitiveTextMatcher.isAllowlisted("192.0.2.55", allowlist: allowlist))
    #expect(!SensitiveTextMatcher.isAllowlisted("192.0.20.55", allowlist: allowlist))
    #expect(SensitiveTextMatcher.isAllowlisted("alice@example.com", allowlist: allowlist))
    #expect(SensitiveTextMatcher.isAllowlisted("ALICE@EXAMPLE.COM", allowlist: allowlist))
    #expect(!SensitiveTextMatcher.isAllowlisted("alice@notexample.com", allowlist: allowlist))
    #expect(SensitiveTextMatcher.isAllowlisted("ops@internal.corp", allowlist: allowlist))
    #expect(!SensitiveTextMatcher.isAllowlisted("10.0.0.1", allowlist: allowlist))
}

// MARK: - Overlap Deduplication & Unicode Range Precision

@Test func deduplicatesOverlappingMatchesBySeverityAndSpecificity() {
    let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTYifQ.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"
    let text = """
    Authorization: Bearer \("gho_")aBcDeFgH1234567890abcd
    api_key=\("sk-")proj-abc123def456ghi789jkl012
    Authorization: Bearer \(jwt)
    password=13812345678
    """

    let customConfig = RedactionConfig(customRules: [
        CustomRedactionRule(
            id: "low-priority-overlap",
            label: "Overlap",
            pattern: "aBcDeFgH",
            severity: .user,
            isRegex: false
        )
    ])

    let matches = SensitiveTextMatcher.matches(in: text, config: customConfig)
    assertRangesValid(matches, in: text)

    #expect(matches.count == 4)
    #expect(matches.map(\.ruleID) == [
        "github-token",
        "openai-api-key",
        "jwt-token",
        "kv-secret"
    ])
    #expect(matches.allSatisfy { $0.severity == .high })
    #expect(matches.map(\.matchedText) == [
        "\("gho_")aBcDeFgH1234567890abcd",
        "\("sk-")proj-abc123def456ghi789jkl012",
        jwt,
        "13812345678"
    ])
}

@Test func handlesMultiByteUnicodeAndEmojiAroundMatchesWithExactRanges() {
    let text = "🔐密钥：\("sk-")proj-abc123def456ghi789jkl012｜📱手机：13812345678｜📁路径：/Users/dev_user/测试文件.png｜📧alice@corp.io"

    let matches = SensitiveTextMatcher.matches(in: text)
    assertRangesValid(matches, in: text)

    #expect(matches.map(\.ruleID) == [
        "openai-api-key",
        "cn-mobile-phone",
        "macos-home-user",
        "email-address"
    ])
    #expect(matches.map(\.matchedText) == [
        "\("sk-")proj-abc123def456ghi789jkl012",
        "13812345678",
        "dev_user",
        "alice@corp.io"
    ])
}

@Test func handlesEmptyAndBenignTextAndEdgeOverlapCases() {
    #expect(SensitiveTextMatcher.matches(in: "").isEmpty)
    #expect(SensitiveTextMatcher.matches(in: "Just a normal macOS screenshot note with version 2.0.1.5 and 12:34:56.").isEmpty)

    // Multiple macOS home paths on the same line
    let paths = "cp /Users/alice/a.txt /Users/bob/b.txt"
    let pathMatches = SensitiveTextMatcher.matches(in: paths)
    assertRangesValid(pathMatches, in: paths)
    #expect(pathMatches.map(\.matchedText) == ["alice", "bob"])

    // IPv4-mapped IPv6 deduplicates cleanly against embedded IPv4 (longer span wins)
    let mapped = "peer ::ffff:192.168.1.10 connected"
    let mappedMatches = SensitiveTextMatcher.matches(in: mapped)
    assertRangesValid(mappedMatches, in: mapped)
    #expect(mappedMatches.count == 1)
    #expect(mappedMatches[0].ruleID == "ipv6-address")
    #expect(mappedMatches[0].matchedText == "::ffff:192.168.1.10")

    // Empty custom rule pattern is safely ignored
    let emptyPatternConfig = RedactionConfig(customRules: [
        CustomRedactionRule(id: "empty", label: "Empty", pattern: "", severity: .high, isRegex: false)
    ])
    #expect(SensitiveTextMatcher.matches(in: "benign text", config: emptyPatternConfig).isEmpty)

    // Extra Chinese ID edge cases
    #expect(!SensitiveTextMatcher.isValidChineseIDCard("11010519991301001X")) // month 13
    #expect(!SensitiveTextMatcher.isValidChineseIDCard("11010519990100001X")) // day 00
    #expect(!SensitiveTextMatcher.isValidChineseIDCard("11010519990101001A")) // non-X letter
}

// MARK: - Code Review Regressions (CJK Boundaries, Trailing Periods, KV Delimiters, Polish)

@Test func detectsCJKAdjacentSecretsAcrossAllBuiltInRules() {
    let googleKey = "\("AIza")SyD-1234567890abcdefGHIJKLMNOPQRSTU" // 4 + 35 = 39 chars
    let slackToken = ["xoxb", "1234567890", "123456789012", "aBcDeFgHiJkLmNoPqRsTuVwX"].joined(separator: "-")
    let cases: [(text: String, expectedRuleID: String, expectedMatch: String)] = [
        ("密钥\("AKIA")IOSFODNN7EXAMPLE已过期", "aws-access-key", "\("AKIA")IOSFODNN7EXAMPLE"),
        ("密钥\(googleKey)已泄露", "google-api-key", googleKey),
        ("令牌\(slackToken)过期", "slack-token", slackToken),
        ("凭证Bearer OpaqueTok_9a8b7c6d5e4f3g2h", "bearer-token", "OpaqueTok_9a8b7c6d5e4f3g2h"),
        ("路径/Users/dev_user请查收", "macos-home-user", "dev_user"),
        ("我的password=MyS3cr3tPass", "kv-secret", "MyS3cr3tPass")
    ]

    for testCase in cases {
        let matches = SensitiveTextMatcher.matches(in: testCase.text)
        assertRangesValid(matches, in: testCase.text)
        #expect(matches.count == 1)
        #expect(matches.first?.ruleID == testCase.expectedRuleID)
        #expect(matches.first?.matchedText == testCase.expectedMatch)
    }
}

@Test func preservesTrailingSentencePeriodsForEmailsIPv4AndMacOSUsers() {
    let emailText = "Contact alice@corp.io. Also alice@corp.co.uk and invalid alice@corp.co.1"
    let emailMatches = SensitiveTextMatcher.matches(in: emailText)
    assertRangesValid(emailMatches, in: emailText)
    #expect(emailMatches.map(\.ruleID) == ["email-address", "email-address"])
    #expect(emailMatches.map(\.matchedText) == ["alice@corp.io", "alice@corp.co.uk"])

    let ipv4Text = "Host is 10.0.1.25. Reject 1.2.3.4.5 and 1.2.3.4.a."
    let ipv4Matches = SensitiveTextMatcher.matches(in: ipv4Text)
    assertRangesValid(ipv4Matches, in: ipv4Text)
    #expect(ipv4Matches.map(\.ruleID) == ["ipv4-address"])
    #expect(ipv4Matches.map(\.matchedText) == ["10.0.1.25"])

    let userText = "Home directory is /Users/dev_user. Also /Users/alice.smith."
    let userMatches = SensitiveTextMatcher.matches(in: userText)
    assertRangesValid(userMatches, in: userText)
    #expect(userMatches.map(\.ruleID) == ["macos-home-user", "macos-home-user"])
    #expect(userMatches.map(\.matchedText) == ["dev_user", "alice.smith"])
}

@Test func stopsUnquotedKVSecretAtCJKPunctuationAndSuppressesAuthSchemeKeywords() {
    let text1 = "password=MyS3cr3tPass，请保管"
    let matches1 = SensitiveTextMatcher.matches(in: text1)
    assertRangesValid(matches1, in: text1)
    #expect(matches1.map(\.ruleID) == ["kv-secret"])
    #expect(matches1.map(\.matchedText) == ["MyS3cr3tPass"])

    let text2 = "password=MyS3cr3tPass｜📱手机：13812345678"
    let matches2 = SensitiveTextMatcher.matches(in: text2)
    assertRangesValid(matches2, in: text2)
    #expect(matches2.map(\.ruleID) == ["kv-secret", "cn-mobile-phone"])
    #expect(matches2.map(\.matchedText) == ["MyS3cr3tPass", "13812345678"])

    // Quoted KV values remain Unicode-capable; unquoted trailing period is trimmed
    let text3 = #"password="我的密码1234" and token=abc123def456."#
    let matches3 = SensitiveTextMatcher.matches(in: text3)
    assertRangesValid(matches3, in: text3)
    #expect(matches3.map(\.ruleID) == ["kv-secret", "kv-secret"])
    #expect(matches3.map(\.matchedText) == ["我的密码1234", "abc123def456"])

    // auth_token: Bearer <token> must redact ONLY the token, not "Bearer"
    let bearerKV = "auth_token: Bearer OpaqueTok_9a8b7c6d5e4f3g2h"
    let bearerMatches = SensitiveTextMatcher.matches(in: bearerKV)
    assertRangesValid(bearerMatches, in: bearerKV)
    #expect(bearerMatches.count == 1)
    #expect(bearerMatches[0].ruleID == "bearer-token")
    #expect(bearerMatches[0].matchedText == "OpaqueTok_9a8b7c6d5e4f3g2h")
}

@Test func supportsAtPrefixedEmailDomainAllowlistAndRejectsRepeatedBearerChars() {
    let atDomainConfig = RedactionConfig(allowlist: ["@corp.example", "@"])
    let emailText = "alice@corp.example and bob@other.io"
    let emailMatches = SensitiveTextMatcher.matches(in: emailText, config: atDomainConfig)
    assertRangesValid(emailMatches, in: emailText)
    #expect(emailMatches.map(\.matchedText) == ["bob@other.io"])
    #expect(SensitiveTextMatcher.isAllowlisted("alice@example.com", allowlist: ["@example.com"]))
    #expect(!SensitiveTextMatcher.isAllowlisted("alice@notexample.com", allowlist: ["@example.com"]))

    let repeatedBearer = "Authorization: Bearer aaaaaaaaaaaaaaaa and Bearer AAAAAAAAAAAAAAAA"
    #expect(SensitiveTextMatcher.matches(in: repeatedBearer).isEmpty)
}
