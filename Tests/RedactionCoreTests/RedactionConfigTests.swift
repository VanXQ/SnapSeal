import CanvasModel
import Foundation
import Testing
@testable import RedactionCore

private func makeTempConfigURL(fileName: String = "redact-rules.json") throws -> (directory: URL, fileURL: URL) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("snapseal-redaction-config-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return (dir, dir.appendingPathComponent(fileName, isDirectory: false))
}

@Test func missingConfigFileReturnsDefaultsAndBuiltInAllowlist() throws {
    let (dir, fileURL) = try makeTempConfigURL()
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = RedactionConfigStore(configURL: fileURL)
    let result = store.currentResult()

    #expect(result.fileExists == false)
    #expect(result.sourceURL == fileURL)
    #expect(result.warnings.isEmpty)
    #expect(result.validCustomRules.isEmpty)
    #expect(result.hasFatalParseError == false)
    #expect(result.config == RedactionConfig.default)
    #expect(result.config.version == 1)
    #expect(result.config.defaultStyle == .smartFill)
    #expect(result.config.enableHighRiskCopyGuard == true)

    let effective = result.config.effectiveAllowlist
    for builtIn in ["127.0.0.1", "0.0.0.0", "localhost", "example.com", "192.0.2.*"] {
        #expect(effective.contains(builtIn))
    }
}

@Test func validJSONFullRoundTripMergesAllowlistAndParsesRegexAndLiteralRules() throws {
    let json = """
    {
      "version": 1,
      "defaultStyle": "pixelate",
      "enableHighRiskCopyGuard": false,
      "allowlist": ["127.0.0.1", "LOCALHOST", "  internal.corp  ", "internal.corp", "staging.local"],
      "customRules": [
        {
          "id": "home-nas",
          "label": "家庭设备",
          "pattern": "\\\\bmy-nas\\\\.tail[a-z0-9]+\\\\.ts\\\\.net\\\\b",
          "severity": "medium",
          "isRegex": true
        },
        {
          "id": "real-name",
          "label": "自定义词",
          "pattern": "示例敏感词",
          "severity": "high",
          "isRegex": false
        }
      ]
    }
    """

    let data = try #require(json.data(using: .utf8))
    let result = RedactionConfigParser.parse(data: data)

    #expect(result.fileExists == true)
    #expect(result.hasFatalParseError == false)
    #expect(result.warnings.isEmpty)
    #expect(result.config.version == 1)
    #expect(result.config.defaultStyle == .pixelate)
    #expect(result.config.enableHighRiskCopyGuard == false)
    #expect(result.config.allowlist == ["127.0.0.1", "LOCALHOST", "internal.corp", "internal.corp", "staging.local"])
    #expect(result.config.effectiveAllowlist == [
        "127.0.0.1",
        "0.0.0.0",
        "localhost",
        "example.com",
        "192.0.2.*",
        "internal.corp",
        "staging.local"
    ])

    let expectedRules = [
        CustomRedactionRule(
            id: "home-nas",
            label: "家庭设备",
            pattern: #"\bmy-nas\.tail[a-z0-9]+\.ts\.net\b"#,
            severity: .medium,
            isRegex: true
        ),
        CustomRedactionRule(
            id: "real-name",
            label: "自定义词",
            pattern: "示例敏感词",
            severity: .high,
            isRegex: false
        )
    ]
    #expect(result.validCustomRules == expectedRules)
    #expect(result.config.customRules == expectedRules)

    let encoded = try JSONEncoder().encode(result.config)
    let reparsed = RedactionConfigParser.parse(data: encoded)
    #expect(reparsed.warnings.isEmpty)
    #expect(reparsed.config == result.config)
    #expect(reparsed.validCustomRules == expectedRules)
}

@Test func corruptedJSONFailsOpenWithReadableWarningAndNeverThrows() throws {
    let corrupted = try #require("{ \"version\": 1, \"defaultStyle\": ".data(using: .utf8))
    let result = RedactionConfigParser.parse(data: corrupted)

    #expect(result.config == RedactionConfig.default)
    #expect(result.validCustomRules.isEmpty)
    #expect(result.fileExists == true)
    #expect(result.hasFatalParseError == true)
    #expect(result.warnings.count == 1)
    #expect(!result.warnings[0].isEmpty)

    let arrayRoot = try #require("[1, 2, 3]".data(using: .utf8))
    let arrayResult = RedactionConfigParser.parse(data: arrayRoot)
    #expect(arrayResult.config == RedactionConfig.default)
    #expect(arrayResult.hasFatalParseError == true)
    #expect(arrayResult.warnings.count == 1)
}

@Test func invalidRegexAndEmptyPatternRulesAreSkippedWhileValidRulesSurvive() throws {
    let json = """
    {
      "version": 1,
      "defaultStyle": "blur",
      "enableHighRiskCopyGuard": true,
      "customRules": [
        {
          "id": "broken-regex",
          "label": "Broken Regex",
          "pattern": "[unclosed",
          "severity": "high",
          "isRegex": true
        },
        {
          "id": "good-regex",
          "label": "Internal Token",
          "pattern": "TOK-[0-9]{6}",
          "severity": "high",
          "isRegex": true
        },
        {
          "id": "empty-pattern",
          "label": "Empty",
          "pattern": "   ",
          "severity": "medium",
          "isRegex": false
        }
      ]
    }
    """

    let result = RedactionConfigParser.parse(data: try #require(json.data(using: .utf8)))

    #expect(result.hasFatalParseError == false)
    #expect(result.config.defaultStyle == .blur)
    #expect(result.validCustomRules.count == 1)
    #expect(result.validCustomRules[0].id == "good-regex")
    #expect(result.config.customRules == result.validCustomRules)
    #expect(result.warnings.count == 2)
    #expect(result.warnings.contains { $0.contains("broken-regex") })
    #expect(result.warnings.contains { $0.contains("empty-pattern") })
}

@Test func unknownDefaultStyleAndNonBooleanCopyGuardFallbackWithWarningsWhilePreservingRules() throws {
    let json = """
    {
      "version": 2,
      "defaultStyle": "mosaic-unknown",
      "enableHighRiskCopyGuard": 1,
      "allowlist": ["ok.local", 42, ""],
      "customRules": [
        {
          "id": "keep-me",
          "label": "Keep Me",
          "pattern": "SECRET_KEYWORD",
          "severity": "unknown-level",
          "isRegex": false
        }
      ]
    }
    """

    let result = RedactionConfigParser.parse(data: try #require(json.data(using: .utf8)))

    #expect(result.hasFatalParseError == false)
    #expect(result.config.version == RedactionConfig.currentVersion)
    #expect(result.config.defaultStyle == .smartFill)
    #expect(result.config.enableHighRiskCopyGuard == true)
    #expect(result.config.allowlist == ["ok.local"])
    #expect(result.validCustomRules.count == 1)
    #expect(result.validCustomRules[0].id == "keep-me")
    #expect(result.validCustomRules[0].severity == .medium)
    #expect(result.warnings.count >= 5)
}

@Test func storeHotReloadsAcrossMissingV1AndSameSecondV2Overwrites() throws {
    let (dir, fileURL) = try makeTempConfigURL()
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = RedactionConfigStore(configURL: fileURL)

    // 1. Initial missing state
    let initial = store.currentResult()
    #expect(initial.fileExists == false)
    #expect(initial.config.defaultStyle == .smartFill)

    // 2. Write v1 JSON
    let v1 = """
    {
      "version": 1,
      "defaultStyle": "pixelate",
      "enableHighRiskCopyGuard": false,
      "allowlist": ["v1.local"],
      "customRules": []
    }
    """
    try v1.data(using: .utf8)!.write(to: fileURL, options: .atomic)

    let loadedV1 = store.currentResult()
    #expect(loadedV1.fileExists == true)
    #expect(loadedV1.warnings.isEmpty)
    #expect(loadedV1.config.defaultStyle == .pixelate)
    #expect(loadedV1.config.enableHighRiskCopyGuard == false)
    #expect(loadedV1.config.allowlist == ["v1.local"])

    // 3. Immediately overwrite with v2 JSON within the same second (atomic write)
    let v2 = """
    {
      "version": 1,
      "defaultStyle": "blur",
      "enableHighRiskCopyGuard": true,
      "allowlist": ["v2.local"],
      "customRules": [
        { "id": "r2", "label": "R2", "pattern": "CONFIDENTIAL", "severity": "high", "isRegex": false }
      ]
    }
    """
    try v2.data(using: .utf8)!.write(to: fileURL, options: .atomic)

    let loadedV2 = store.currentResult()
    #expect(loadedV2.fileExists == true)
    #expect(loadedV2.warnings.isEmpty)
    #expect(loadedV2.config.defaultStyle == .blur)
    #expect(loadedV2.config.enableHighRiskCopyGuard == true)
    #expect(loadedV2.config.allowlist == ["v2.local"])
    #expect(loadedV2.validCustomRules.map(\.id) == ["r2"])

    // 4. Delete file -> returns back to missing default
    try FileManager.default.removeItem(at: fileURL)
    let afterDelete = store.currentResult()
    #expect(afterDelete.fileExists == false)
    #expect(afterDelete.config == RedactionConfig.default)
}

@Test func storeSaveEnsureAndUpdateSettingsPreserveUserRulesAndProtectCorruptedFile() throws {
    let (dir, _) = try makeTempConfigURL()
    defer { try? FileManager.default.removeItem(at: dir) }

    let nestedURL = dir.appendingPathComponent("nested/snapseal/redact-rules.json", isDirectory: false)
    let store = RedactionConfigStore(configURL: nestedURL)

    // ensureConfigFileExists creates parent directories and writes clean sample JSON
    let createdURL = try store.ensureConfigFileExists()
    #expect(createdURL == nestedURL)
    #expect(FileManager.default.fileExists(atPath: nestedURL.path))

    let sampleLoaded = store.currentResult()
    #expect(sampleLoaded.fileExists == true)
    #expect(sampleLoaded.warnings.isEmpty)
    #expect(sampleLoaded.config == RedactionConfig.default)
    #expect(sampleLoaded.config.customRules.isEmpty)

    // save writes full config cleanly and round-trips
    let customRule = CustomRedactionRule(
        id: "corp-key",
        label: "Corp Key",
        pattern: "CORP-[A-Z0-9]{8}",
        severity: .high,
        isRegex: true
    )
    let customConfig = RedactionConfig(
        version: 1,
        defaultStyle: .smartFill,
        enableHighRiskCopyGuard: true,
        allowlist: ["127.0.0.1", "my.internal"],
        customRules: [customRule]
    )
    try store.save(customConfig)

    let afterSave = store.reload()
    #expect(afterSave.warnings.isEmpty)
    #expect(afterSave.config == customConfig)

    // updateSettings modifies only requested fields and preserves allowlist & customRules
    let updated = try store.updateSettings(defaultStyle: .pixelate, enableHighRiskCopyGuard: false)
    #expect(updated.warnings.isEmpty)
    #expect(updated.config.defaultStyle == .pixelate)
    #expect(updated.config.enableHighRiskCopyGuard == false)
    #expect(updated.config.allowlist == ["127.0.0.1", "my.internal"])
    #expect(updated.config.customRules == [customRule])

    // Calling ensureConfigFileExists on an existing file does not overwrite it
    _ = try store.ensureConfigFileExists()
    #expect(store.reload().config.defaultStyle == .pixelate)

    // Corrupted file on disk: updateSettings must refuse to overwrite it
    let corruptedContent = "{ not valid json"
    try corruptedContent.data(using: .utf8)!.write(to: nestedURL, options: .atomic)

    do {
        _ = try store.updateSettings(defaultStyle: .blur)
        Issue.record("Expected updateSettings to throw cannotModifyCorruptedConfig")
    } catch let error as RedactionConfigStoreError {
        if case .cannotModifyCorruptedConfig(let url, let warnings) = error {
            #expect(url == nestedURL)
            #expect(!warnings.isEmpty)
        } else {
            Issue.record("Unexpected RedactionConfigStoreError: \(error)")
        }
    }

    // Verify original corrupted bytes were NOT clobbered
    let untouched = try String(contentsOf: nestedURL, encoding: .utf8)
    #expect(untouched == corruptedContent)
}

@Test func sampleJSONDataParsesCleanlyWithZeroWarnings() {
    let data = RedactionConfig.sampleJSONData()
    let parsed = RedactionConfigParser.parse(data: data)

    #expect(parsed.warnings.isEmpty)
    #expect(parsed.hasFatalParseError == false)
    #expect(parsed.config == RedactionConfig.default)
    #expect(parsed.config.customRules.isEmpty)
}

@Test func updateSettingsPreservesInvalidRegexRuleAndExtraJSONKeysOnDisk() throws {
    let (dir, fileURL) = try makeTempConfigURL()
    defer { try? FileManager.default.removeItem(at: dir) }

    let rawJSON = """
    {
      "_comment": "Hand-edited team rules",
      "teamMetadata": {
        "owner": "security-ops",
        "revision": 7
      },
      "version": 1,
      "defaultStyle": "smartFill",
      "enableHighRiskCopyGuard": true,
      "allowlist": ["keep.internal"],
      "customRules": [
        {
          "id": "wip-broken-regex",
          "label": "WIP Broken",
          "pattern": "[unclosed",
          "severity": "high",
          "isRegex": true
        },
        {
          "id": "valid-literal",
          "label": "Valid Literal",
          "pattern": "PROJECT_OMEGA",
          "severity": "medium",
          "isRegex": false
        }
      ]
    }
    """
    try rawJSON.data(using: .utf8)!.write(to: fileURL, options: .atomic)

    let store = RedactionConfigStore(configURL: fileURL)
    let updated = try store.updateSettings(defaultStyle: .blur, enableHighRiskCopyGuard: false)

    #expect(updated.hasFatalParseError == false)
    #expect(updated.config.defaultStyle == .blur)
    #expect(updated.config.enableHighRiskCopyGuard == false)
    #expect(updated.config.allowlist == ["keep.internal"])
    #expect(updated.validCustomRules.map(\.id) == ["valid-literal"])
    #expect(updated.warnings.contains { $0.contains("wip-broken-regex") })

    // Verify raw JSON on disk kept both the broken rule AND unknown extra keys untouched
    let diskData = try Data(contentsOf: fileURL)
    let diskObject = try #require(JSONSerialization.jsonObject(with: diskData) as? [String: Any])
    #expect(diskObject["_comment"] as? String == "Hand-edited team rules")
    let metadata = try #require(diskObject["teamMetadata"] as? [String: Any])
    #expect(metadata["owner"] as? String == "security-ops")
    #expect(metadata["revision"] as? Int == 7)
    let diskRules = try #require(diskObject["customRules"] as? [[String: Any]])
    #expect(diskRules.count == 2)
    #expect(diskRules[0]["id"] as? String == "wip-broken-regex")
    #expect(diskRules[0]["pattern"] as? String == "[unclosed")
    #expect(diskRules[1]["id"] as? String == "valid-literal")
}

@Test func duplicateCustomRuleIDsIncludingExplicitVsFallbackAreDisambiguatedWithWarnings() throws {
    let json = """
    {
      "version": 1,
      "customRules": [
        {
          "id": "custom-rule-2",
          "label": "Explicit Named Like Fallback",
          "pattern": "FIRST_SECRET",
          "severity": "high",
          "isRegex": false
        },
        {
          "label": "Missing ID Collides With Explicit",
          "pattern": "SECOND_SECRET",
          "severity": "medium",
          "isRegex": false
        },
        {
          "id": "dup-rule",
          "label": "Dup First",
          "pattern": "DUP_ONE",
          "severity": "medium",
          "isRegex": false
        },
        {
          "id": "dup-rule-2",
          "label": "Preoccupied Suffix",
          "pattern": "DUP_PREOCCUPIED",
          "severity": "medium",
          "isRegex": false
        },
        {
          "id": "dup-rule",
          "label": "Dup Second Skips Taken -2",
          "pattern": "DUP_TWO",
          "severity": "medium",
          "isRegex": false
        }
      ]
    }
    """

    let result = RedactionConfigParser.parse(data: try #require(json.data(using: .utf8)))

    #expect(result.hasFatalParseError == false)
    let ids = result.validCustomRules.map(\.id)
    #expect(ids == [
        "custom-rule-2",
        "custom-rule-2-2",
        "dup-rule",
        "dup-rule-2",
        "dup-rule-3"
    ])
    #expect(Set(ids).count == ids.count)
    #expect(result.warnings.contains { $0.contains("custom-rule-2") && $0.contains("custom-rule-2-2") })
    #expect(result.warnings.contains { $0.contains("dup-rule") && $0.contains("dup-rule-3") })
}

@Test func emptyZeroByteConfigFileFailsOpenWithFatalParseErrorAndWarning() throws {
    let directResult = RedactionConfigParser.parse(data: Data())
    #expect(directResult.hasFatalParseError == true)
    #expect(directResult.config == RedactionConfig.default)
    #expect(directResult.validCustomRules.isEmpty)
    #expect(directResult.warnings.count == 1)

    let (dir, fileURL) = try makeTempConfigURL()
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data().write(to: fileURL, options: .atomic)

    let store = RedactionConfigStore(configURL: fileURL)
    let diskResult = store.currentResult()
    #expect(diskResult.fileExists == true)
    #expect(diskResult.hasFatalParseError == true)
    #expect(diskResult.config == RedactionConfig.default)
    #expect(!diskResult.warnings.isEmpty)
}

@Test func versionTrueAndIsRegexOneAreStrictlyRejectedAsWrongTypes() throws {
    let json = """
    {
      "version": true,
      "customRules": [
        {
          "id": "int-is-regex",
          "label": "Int IsRegex",
          "pattern": "[literal-not-regex",
          "severity": "high",
          "isRegex": 1
        }
      ]
    }
    """

    let result = RedactionConfigParser.parse(data: try #require(json.data(using: .utf8)))

    #expect(result.hasFatalParseError == false)
    #expect(result.config.version == RedactionConfig.currentVersion)
    #expect(result.warnings.contains { $0.contains("version") })
    #expect(result.warnings.contains { $0.contains("isRegex") && $0.contains("int-is-regex") })
    // Because isRegex defaulted to false, "[literal-not-regex" is kept as a literal rule rather than failing regex compilation
    #expect(result.validCustomRules.count == 1)
    #expect(result.validCustomRules[0].id == "int-is-regex")
    #expect(result.validCustomRules[0].isRegex == false)
    #expect(result.validCustomRules[0].pattern == "[literal-not-regex")
}

@Test func directoryAtConfigURLFailsOpenAndBlocksUpdateSettings() throws {
    let (dir, fileURL) = try makeTempConfigURL()
    defer { try? FileManager.default.removeItem(at: dir) }

    // Create a directory at configURL instead of a regular file
    try FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: true)

    let store = RedactionConfigStore(configURL: fileURL)
    let result = store.currentResult()

    #expect(result.fileExists == true)
    #expect(result.hasFatalParseError == true)
    #expect(result.config == RedactionConfig.default)
    #expect(result.validCustomRules.isEmpty)
    #expect(!result.warnings.isEmpty)

    do {
        _ = try store.updateSettings(defaultStyle: .pixelate)
        Issue.record("Expected updateSettings to throw cannotModifyCorruptedConfig for directory at configURL")
    } catch let error as RedactionConfigStoreError {
        if case .cannotModifyCorruptedConfig(let url, let warnings) = error {
            #expect(url == fileURL)
            #expect(!warnings.isEmpty)
        } else {
            Issue.record("Unexpected RedactionConfigStoreError: \(error)")
        }
    }
}
