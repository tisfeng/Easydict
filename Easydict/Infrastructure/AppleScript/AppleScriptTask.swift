//
//  AppleScriptTask.swift
//  Easydict
//
//  Created by tisfeng on 2024/9/8.
//

import Foundation

// MARK: - AppleScriptTask

/// Centralizes AppleScript execution on a shared serial background queue with timeout control,
/// compiled-script caching, and unified `QueryError` mapping.
enum AppleScriptTask {
    // MARK: Internal

    /// Runs the Apple Translation shortcut with query-string encoded parameters.
    static func runTranslateShortcut(parameters: [String: String]) async throws -> String? {
        let escapedInput = escapeAppleScriptString((parameters as [String: Any]).queryString)
        let script = """
        with timeout of 10 seconds
            tell application "Shortcuts Events"
                run the shortcut named "\(AppConstants.translateShortcutName)" with input "\(escapedInput)"
            end tell
        end timeout
        """
        return try await runAppleScript(script)
    }

    /// Runs an AppleScript string on the shared serial background queue with timeout control.
    ///
    /// - Parameters:
    ///   - appleScript: The AppleScript source string to execute.
    ///   - timeout: Maximum execution time in seconds, including queue wait time. Defaults to 10.
    ///   - cacheCompiled: Whether to reuse a precompiled `NSAppleScript` instance for this source.
    ///     Enable only for static, repeatedly invoked scripts so dynamic inputs do not churn the cache.
    /// - Returns: The script's optional string result.
    /// - Throws: `QueryError` when script creation, compilation, execution, or timeout fails.
    @discardableResult
    static func runAppleScript(
        _ appleScript: String,
        timeout: TimeInterval = 10,
        cacheCompiled: Bool = false
    ) async throws
        -> String? {
        let deadline = DispatchTime.now() + timeout
        do {
            return try await Task.withTimeout(seconds: timeout) {
                try await executeOnScriptQueue(
                    appleScript,
                    deadline: deadline,
                    cacheCompiled: cacheCompiled
                )
            }
        } catch is TaskTimeoutError {
            throw makeError(
                "AppleScript execution timed out after \(timeout) seconds",
                appleScript: appleScript
            )
        }
    }

    // MARK: Private

    /// Serial queue that guards both `NSAppleScript` execution and `compiledScripts`.
    private static let scriptQueue = DispatchQueue(
        label: "com.izual.Easydict.apple-script",
        qos: .userInitiated
    )

    /// Bounded cache of compiled `NSAppleScript` instances, accessed exclusively on `scriptQueue`.
    private nonisolated(unsafe) static var compiledScripts: [String: NSAppleScript] = [:]
    private static let maxCachedScripts = 16

    private static func executeOnScriptQueue(
        _ appleScript: String,
        deadline: DispatchTime,
        cacheCompiled: Bool
    ) async throws
        -> String? {
        try await withCheckedThrowingContinuation { continuation in
            scriptQueue.async {
                guard DispatchTime.now() < deadline else {
                    continuation.resume(throwing: TaskTimeoutError())
                    return
                }

                do {
                    let script = try resolveScript(appleScript, cacheCompiled: cacheCompiled)
                    var errorInfo: NSDictionary?
                    let output = script.executeAndReturnError(&errorInfo)

                    if let errorInfo {
                        if cacheCompiled {
                            // Evict on failure so dictionary or app updates self-heal on next call.
                            compiledScripts.removeValue(forKey: appleScript)
                        }
                        let message =
                            errorInfo[NSAppleScript.errorMessage] as? String
                                ?? "Run AppleScript error"
                        throw makeError(message, appleScript: appleScript)
                    }

                    continuation.resume(returning: output.stringValue)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Resolves a script instance on `scriptQueue`, compiling and caching it when requested.
    private static func resolveScript(
        _ appleScript: String,
        cacheCompiled: Bool
    ) throws
        -> NSAppleScript {
        if cacheCompiled, let cached = compiledScripts[appleScript] {
            return cached
        }

        guard let script = NSAppleScript(source: appleScript) else {
            throw makeError("Failed to create AppleScript instance", appleScript: appleScript)
        }

        if cacheCompiled {
            var errorInfo: NSDictionary?
            guard script.compileAndReturnError(&errorInfo) else {
                let message =
                    errorInfo?[NSAppleScript.errorMessage] as? String
                        ?? "Run AppleScript error"
                throw makeError(message, appleScript: appleScript)
            }
            if compiledScripts.count >= maxCachedScripts {
                compiledScripts.removeAll(keepingCapacity: true)
            }
            compiledScripts[appleScript] = script
        }

        return script
    }

    private static func escapeAppleScriptString(_ string: String) -> String {
        string
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func makeError(_ message: String, appleScript: String) -> QueryError {
        .init(type: .appleScript, message: message, errorDataMessage: appleScript)
    }
}
