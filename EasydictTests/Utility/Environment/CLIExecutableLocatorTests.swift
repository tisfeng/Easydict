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
    @Test("firstExecutablePath filters login-shell banners and non-matching executables")
    func firstExecutablePathFiltersBanner() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let otherURL = dir.appendingPathComponent("other-cli")
        try "#!/bin/sh\nexit 0\n".write(to: otherURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: otherURL.path)

        let binaryURL = dir.appendingPathComponent("demo-cli")
        try "#!/bin/sh\nexit 0\n".write(to: binaryURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)

        let raw = """
        Welcome banner
        \(otherURL.path)
        \(binaryURL.path)
        """
        #expect(CLIExecutableLocator.firstExecutablePath(in: raw, binaryName: "demo-cli") == binaryURL.path)

        try FileManager.default.removeItem(at: binaryURL)
        #expect(CLIExecutableLocator.firstExecutablePath(in: raw, binaryName: "demo-cli") == nil)
    }

    @Test("detectPath locates real fallback executable and returns nil when absent")
    func locatorFallbackPaths() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let uniqueName = "easydict-missing-\(UUID().uuidString)"
        let fallbackURL = dir.appendingPathComponent(uniqueName)
        try "#!/bin/sh\nexit 0\n".write(to: fallbackURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fallbackURL.path)

        let locator = CLIExecutableLocator(
            binaryName: uniqueName,
            fallbackPaths: ["/nonexistent/\(uniqueName)", fallbackURL.path]
        )
        #expect(locator.detectPath() == fallbackURL.path)
        #expect(locator.detectPath() == fallbackURL.path)

        try FileManager.default.removeItem(at: fallbackURL)
        #expect(locator.detectPath() == nil)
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
        let extracted = envHelper.extract(fromData: Data(output.utf8))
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
