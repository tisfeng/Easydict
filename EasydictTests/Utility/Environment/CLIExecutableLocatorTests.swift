//
//  CLIExecutableLocatorTests.swift
//  EasydictTests
//

@testable import Easydict
import Foundation
import Testing

// MARK: - CLIExecutableLocatorTests

@Suite("CLIExecutableLocator")
struct CLIExecutableLocatorTests {
    @Test("filters login-shell banners, caches result, and revalidates executable availability")
    func locatorFiltersBannerCachesAndRevalidates() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let binaryURL = dir.appendingPathComponent("demo-cli")
        try "#!/bin/sh\nexit 0\n".write(to: binaryURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)

        let probeCount = LockedCounter()
        let locator = CLIExecutableLocator(
            binaryName: "demo-cli",
            fallbackPaths: [],
            runLoginShell: { _ in
                probeCount.increment()
                return """
                Welcome banner
                /usr/bin/other-cli
                \(binaryURL.path)
                """
            }
        )

        #expect(locator.detectPath() == binaryURL.path)
        #expect(locator.detectPath() == binaryURL.path)
        #expect(probeCount.value() == 1)

        // Removing the executable invalidates the cached path on next lookup.
        try FileManager.default.removeItem(at: binaryURL)
        #expect(locator.detectPath() == nil)
        #expect(probeCount.value() == 2)
    }

    @Test("falls back to candidate paths when login shell returns nothing")
    func locatorFallbackPaths() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fallbackURL = dir.appendingPathComponent("demo-cli")
        try "#!/bin/sh\nexit 0\n".write(to: fallbackURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fallbackURL.path)

        let locator = CLIExecutableLocator(
            binaryName: "demo-cli",
            fallbackPaths: ["/nonexistent/demo-cli", fallbackURL.path],
            runLoginShell: { _ in nil }
        )
        #expect(locator.detectPath() == fallbackURL.path)

        let missingLocator = CLIExecutableLocator(
            binaryName: "demo-cli",
            fallbackPaths: ["/nonexistent/demo-cli"],
            runLoginShell: { _ in nil }
        )
        #expect(missingLocator.detectPath() == nil)
    }

    @Test("CLIShellEnvironment parses sentinel-framed output and merges allowlisted keys")
    func shellEnvironmentExtractAndMerge() {
        let envHelper = CLIShellEnvironment(
            allowedKeys: ["PATH", "DEMO_TOKEN", "EMPTY_ALLOWED"],
            beginSentinel: "__BEGIN__",
            endSentinel: "__END__"
        )
        #expect(CLIEnvironment.resolveLoginShellPath(environmentShell: "/bin/sh") == "/bin/sh")
        #expect(CLIEnvironment.resolveLoginShellPath(environmentShell: "/tmp/not-a-shell") == "/bin/zsh")
        #expect(envHelper.command(shellPath: "/bin/zsh").contains("/usr/bin/env -0"))

        let output = """
        banner noise
        __BEGIN__
        PATH=/opt/homebrew/bin:/usr/bin\0DEMO_TOKEN=abc=123\0IGNORED=secret\0
        __END__
        """
        let extracted = envHelper.extract(from: output)
        #expect(extracted?["PATH"] == "/opt/homebrew/bin:/usr/bin")
        #expect(extracted?["DEMO_TOKEN"] == "abc=123")
        #expect(extracted?["IGNORED"] == nil)

        let merged = envHelper.merge(
            inherited: ["PATH": "/usr/bin", "EMPTY_ALLOWED": ""],
            loginShell: ["PATH": "/opt/homebrew/bin:/usr/bin", "DEMO_TOKEN": "abc=123", "EMPTY_ALLOWED": "shell"]
        )
        #expect(merged["PATH"] == "/usr/bin:/opt/homebrew/bin")
        #expect(merged["DEMO_TOKEN"] == "abc=123")
        #expect(merged["EMPTY_ALLOWED"] == "")

        var rawData = Data("__BEGIN__\nIGNORED_BIN=".utf8)
        rawData.append(contentsOf: [0xFF, 0xFE, 0x00])
        rawData.append(Data("DEMO_TOKEN=safe_val\0\n__END__\n".utf8))
        #expect(envHelper.extract(fromData: rawData)?["DEMO_TOKEN"] == "safe_val")
    }
}

// MARK: - LockedCounter

private final class LockedCounter: @unchecked Sendable {
    // MARK: Internal

    func increment() {
        lock.withLock { count += 1 }
    }

    func value() -> Int {
        lock.withLock { count }
    }

    // MARK: Private

    private let lock = NSLock()
    private var count = 0
}
