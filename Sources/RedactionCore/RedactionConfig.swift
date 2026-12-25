import CanvasModel
import CoreFoundation
import Foundation

public struct CustomRedactionRule: Sendable, Equatable, Codable, Identifiable {
    public var id: String
    public var label: String
    public var pattern: String
    public var severity: RedactionSeverity
    public var isRegex: Bool

    public init(
        id: String,
        label: String,
        pattern: String,
        severity: RedactionSeverity = .medium,
        isRegex: Bool = false
    ) {
        self.id = id
        self.label = label
        self.pattern = pattern
        self.severity = severity
        self.isRegex = isRegex
    }
}

public struct RedactionConfig: Sendable, Equatable, Codable {
    public static let currentVersion = 1

    public static let builtInAllowlist: [String] = [
        "127.0.0.1",
        "0.0.0.0",
        "localhost",
        "example.com",
        "192.0.2.*"
    ]

    public static let defaultAllowlist: [String] = [
        "127.0.0.1",
        "localhost",
        "example.com"
    ]

    public var version: Int
    public var defaultStyle: RedactionStyle
    public var enableHighRiskCopyGuard: Bool
    public var allowlist: [String]
    public var customRules: [CustomRedactionRule]

    public init(
        version: Int = currentVersion,
        defaultStyle: RedactionStyle = .smartFill,
        enableHighRiskCopyGuard: Bool = true,
        allowlist: [String] = defaultAllowlist,
        customRules: [CustomRedactionRule] = []
    ) {
        self.version = version
        self.defaultStyle = defaultStyle
        self.enableHighRiskCopyGuard = enableHighRiskCopyGuard
        self.allowlist = allowlist
        self.customRules = customRules
    }

    public static let `default` = RedactionConfig()

    /// Built-in allowlist merged with trimmed non-empty user allowlist entries,
    /// deduplicated case-insensitively while preserving first-seen order.
    public var effectiveAllowlist: [String] {
        var seen = Set<String>()
        var merged: [String] = []
        merged.reserveCapacity(Self.builtInAllowlist.count + allowlist.count)

        for entry in Self.builtInAllowlist + allowlist {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                merged.append(trimmed)
            }
        }
        return merged
    }

    /// Clean, pretty-printed UTF-8 JSON suitable for initializing `~/.config/snapseal/redact-rules.json`
    /// without introducing false-positive custom rules for new users.
    public static func sampleJSONData() -> Data {
        encodePrettyJSON(.default)
    }

    internal static func encodePrettyJSON(_ config: RedactionConfig) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if var encoded = try? encoder.encode(config) {
            encoded.append(0x0A)
            return encoded
        }
        let fallback = """
        {
          "allowlist" : [
            "127.0.0.1",
            "localhost",
            "example.com"
          ],
          "customRules" : [],
          "defaultStyle" : "smartFill",
          "enableHighRiskCopyGuard" : true,
          "version" : 1
        }
        """
        return Data(fallback.utf8)
    }
}

public struct RedactionConfigLoadResult: Sendable, Equatable {
    /// Parsed configuration. `config.customRules` holds only validated rules
    /// (matching `validCustomRules`) so downstream matchers never receive broken regexes.
    public let config: RedactionConfig
    public let validCustomRules: [CustomRedactionRule]
    public let warnings: [String]
    public let sourceURL: URL?
    public let fileExists: Bool
    /// `true` when the file failed to read or could not be parsed as a root JSON object.
    public let hasFatalParseError: Bool

    public init(
        config: RedactionConfig,
        validCustomRules: [CustomRedactionRule],
        warnings: [String],
        sourceURL: URL?,
        fileExists: Bool,
        hasFatalParseError: Bool = false
    ) {
        self.config = config
        self.validCustomRules = validCustomRules
        self.warnings = warnings
        self.sourceURL = sourceURL
        self.fileExists = fileExists
        self.hasFatalParseError = hasFatalParseError
    }
}

public enum RedactionConfigParser {
    /// Fail-open JSON parser for `redact-rules.json`.
    /// Never throws: malformed JSON falls back to `RedactionConfig.default` with a readable warning,
    /// and individual malformed fields or broken custom regex rules are skipped without discarding valid entries.
    public static func parse(
        data: Data,
        sourceURL: URL? = nil,
        fileExists: Bool = true
    ) -> RedactionConfigLoadResult {
        let rootObject: Any
        do {
            rootObject = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            return RedactionConfigLoadResult(
                config: .default,
                validCustomRules: [],
                warnings: ["Failed to parse redaction config JSON: \(error.localizedDescription). Using defaults."],
                sourceURL: sourceURL,
                fileExists: fileExists,
                hasFatalParseError: true
            )
        }

        guard let root = rootObject as? [String: Any] else {
            return RedactionConfigLoadResult(
                config: .default,
                validCustomRules: [],
                warnings: ["Redaction config root JSON value must be an object. Using defaults."],
                sourceURL: sourceURL,
                fileExists: fileExists,
                hasFatalParseError: true
            )
        }

        var warnings: [String] = []

        // 1. version
        let version = RedactionConfig.currentVersion
        if let rawVersion = root["version"] {
            if let parsedVersion = strictInt(from: rawVersion) {
                if parsedVersion != RedactionConfig.currentVersion {
                    warnings.append(
                        "Unsupported config version \(parsedVersion); expected \(RedactionConfig.currentVersion). Continuing with compatible fields."
                    )
                }
            } else {
                warnings.append(
                    "Invalid 'version' field (expected integer); assuming version \(RedactionConfig.currentVersion)."
                )
            }
        }

        // 2. defaultStyle
        var defaultStyle: RedactionStyle = .smartFill
        if let rawStyle = root["defaultStyle"] {
            if let styleString = rawStyle as? String, let parsedStyle = RedactionStyle(rawValue: styleString) {
                defaultStyle = parsedStyle
            } else {
                warnings.append(
                    "Invalid 'defaultStyle' value '\(String(describing: rawStyle))'; falling back to '\(RedactionStyle.smartFill.rawValue)'."
                )
            }
        }

        // 3. enableHighRiskCopyGuard
        var enableHighRiskCopyGuard = true
        if let rawGuard = root["enableHighRiskCopyGuard"] {
            if let parsedBool = strictBool(from: rawGuard) {
                enableHighRiskCopyGuard = parsedBool
            } else {
                warnings.append(
                    "Invalid 'enableHighRiskCopyGuard' value (expected boolean); falling back to true."
                )
            }
        }

        // 4. allowlist
        var allowlist = RedactionConfig.defaultAllowlist
        if let rawAllowlist = root["allowlist"] {
            if let entries = rawAllowlist as? [Any] {
                var parsedEntries: [String] = []
                parsedEntries.reserveCapacity(entries.count)
                for (index, entry) in entries.enumerated() {
                    guard let stringEntry = entry as? String else {
                        warnings.append("allowlist[\(index)]: expected string entry; skipped.")
                        continue
                    }
                    let trimmed = stringEntry.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty {
                        warnings.append("allowlist[\(index)]: empty string entry; skipped.")
                        continue
                    }
                    parsedEntries.append(trimmed)
                }
                allowlist = parsedEntries
            } else {
                warnings.append("Invalid 'allowlist' field (expected array of strings); falling back to default allowlist.")
            }
        }

        // 5. customRules
        var validCustomRules: [CustomRedactionRule] = []
        var seenRuleIDs = Set<String>()
        if let rawRules = root["customRules"] {
            if let entries = rawRules as? [Any] {
                validCustomRules.reserveCapacity(entries.count)
                for (index, entry) in entries.enumerated() {
                    guard let dict = entry as? [String: Any] else {
                        warnings.append("customRules[\(index)]: expected rule object; skipped.")
                        continue
                    }
                    if let rule = parseCustomRule(
                        dict,
                        index: index,
                        seenRuleIDs: &seenRuleIDs,
                        warnings: &warnings
                    ) {
                        validCustomRules.append(rule)
                    }
                }
            } else {
                warnings.append("Invalid 'customRules' field (expected array); ignoring custom rules.")
            }
        }

        let config = RedactionConfig(
            version: version,
            defaultStyle: defaultStyle,
            enableHighRiskCopyGuard: enableHighRiskCopyGuard,
            allowlist: allowlist,
            customRules: validCustomRules
        )

        return RedactionConfigLoadResult(
            config: config,
            validCustomRules: validCustomRules,
            warnings: warnings,
            sourceURL: sourceURL,
            fileExists: fileExists,
            hasFatalParseError: false
        )
    }

    private static func parseCustomRule(
        _ dict: [String: Any],
        index: Int,
        seenRuleIDs: inout Set<String>,
        warnings: inout [String]
    ) -> CustomRedactionRule? {
        let fallbackID = "custom-rule-\(index + 1)"
        let baseRuleID: String
        if let rawID = dict["id"] as? String {
            let trimmedID = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedID.isEmpty {
                warnings.append("customRules[\(index)]: empty 'id'; using fallback '\(fallbackID)'.")
                baseRuleID = fallbackID
            } else {
                baseRuleID = trimmedID
            }
        } else {
            warnings.append("customRules[\(index)]: missing or invalid 'id'; using fallback '\(fallbackID)'.")
            baseRuleID = fallbackID
        }

        let explicitLabel: String?
        if let rawLabel = dict["label"] as? String {
            let trimmedLabel = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedLabel.isEmpty {
                warnings.append("customRules[\(index)] ('\(baseRuleID)'): empty 'label'; using rule id.")
                explicitLabel = nil
            } else {
                explicitLabel = trimmedLabel
            }
        } else {
            warnings.append("customRules[\(index)] ('\(baseRuleID)'): missing or invalid 'label'; using rule id.")
            explicitLabel = nil
        }

        guard let pattern = dict["pattern"] as? String,
              !pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            warnings.append("customRules[\(index)] ('\(baseRuleID)'): missing or empty 'pattern'; rule skipped.")
            return nil
        }

        var severity: RedactionSeverity = .medium
        if let rawSeverity = dict["severity"] {
            if let severityString = rawSeverity as? String,
               let parsedSeverity = RedactionSeverity(rawValue: severityString) {
                severity = parsedSeverity
            } else {
                warnings.append(
                    "customRules[\(index)] ('\(baseRuleID)'): invalid 'severity' value '\(String(describing: rawSeverity))'; defaulting to '\(RedactionSeverity.medium.rawValue)'."
                )
            }
        }

        var isRegex = false
        if let rawIsRegex = dict["isRegex"] {
            if let parsedBool = strictBool(from: rawIsRegex) {
                isRegex = parsedBool
            } else {
                warnings.append(
                    "customRules[\(index)] ('\(baseRuleID)'): 'isRegex' must be a boolean; defaulting to false."
                )
            }
        }

        if isRegex {
            do {
                _ = try NSRegularExpression(pattern: pattern, options: [])
            } catch {
                warnings.append(
                    "customRules[\(index)] ('\(baseRuleID)'): invalid regex pattern '\(pattern)' (\(error.localizedDescription)); rule skipped."
                )
                return nil
            }
        }

        let finalRuleID: String
        if seenRuleIDs.contains(baseRuleID) {
            var suffix = 2
            while seenRuleIDs.contains("\(baseRuleID)-\(suffix)") {
                suffix += 1
            }
            let disambiguated = "\(baseRuleID)-\(suffix)"
            warnings.append(
                "customRules[\(index)]: duplicate rule id '\(baseRuleID)'; disambiguated to '\(disambiguated)'."
            )
            finalRuleID = disambiguated
        } else {
            finalRuleID = baseRuleID
        }
        seenRuleIDs.insert(finalRuleID)

        return CustomRedactionRule(
            id: finalRuleID,
            label: explicitLabel ?? finalRuleID,
            pattern: pattern,
            severity: severity,
            isRegex: isRegex
        )
    }

    private static func strictBool(from value: Any) -> Bool? {
        guard let number = value as? NSNumber else { return nil }
        guard CFGetTypeID(number as CFTypeRef) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func strictInt(from value: Any) -> Int? {
        guard let number = value as? NSNumber else { return nil }
        guard CFGetTypeID(number as CFTypeRef) != CFBooleanGetTypeID() else { return nil }
        return Int(exactly: number)
    }
}
