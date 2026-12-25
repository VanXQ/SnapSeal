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
          "pattern": "\\\\bhwnas\\\\.tail[a-z0-9]+\\\\.ts\\\\.net\\\\b",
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
            pattern: #"\bhwnas\.tail[a-z0-9]+\.ts\.net\b"#,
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
