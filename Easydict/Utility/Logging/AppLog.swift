//
//  AppLog.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import CocoaLumberjackSwift
import Foundation

// MARK: - AppLog

/// A separate DDLog keeps Easydict's log levels and file retention local to the app.
private enum AppLog {
    // MARK: Internal

    #if DEBUG
    static let level = DDLogLevel.all
    static let asynchronous = false
    #else
    static let level = DDLogLevel.info
    static let asynchronous = true
    #endif

    static let logger: DDLog = {
        let logger = DDLog()
        let console = DDOSLogger.sharedInstance
        console.logFormatter = AppLogFormatter(includeTimestamp: false)
        logger.add(console)

        let directory = AppPathManager.current.appLogDirectory.appendingPathComponent("Default", isDirectory: true)
        let files = DDLogFileManagerDefault(logsDirectory: directory.path)
        files.maximumNumberOfLogFiles = 100
        files.logFilesDiskQuota = 20 * 1024 * 1024
        let fileLogger = DDFileLogger(logFileManager: files)
        fileLogger.logFormatter = AppLogFormatter(includeTimestamp: true)
        logger.add(fileLogger, with: level)

        let identifier = Bundle.main.bundleIdentifier ?? ""
        DDLogInfo(
            "\n=========>\n🚀 \(identifier) 启动 AppLog(Default)...\n\(systemInformation)\n日志文件夹:\n\(directory.path)\n<=========\n",
            level: level, asynchronous: asynchronous, ddlog: logger
        )
        return logger
    }()

    // MARK: Private

    /// Keep pretty-printing local to diagnostics without changing Foundation's collection descriptions.
    private static var systemInformation: String {
        let information = DeviceSystemInfo.getDeviceSystemInfo()
        #if DEBUG
        if let data = try? JSONSerialization.data(withJSONObject: information, options: [.prettyPrinted, .sortedKeys]) {
            return String(data: data, encoding: .utf8) ?? information.description
        }
        #endif
        return (information as NSDictionary).description
    }
}

// MARK: - AppLogFormatter

/// Each destination has a separate formatter. Only log files include the local timestamp.
private final class AppLogFormatter: NSObject, DDLogFormatter {
    // MARK: Lifecycle

    init(includeTimestamp: Bool) {
        if includeTimestamp {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
            self.dateFormatter = formatter
        } else {
            self.dateFormatter = nil
        }
    }

    // MARK: Internal

    func format(message: DDLogMessage) -> String? {
        let timestamp = dateFormatter.map { $0.string(from: message.timestamp) + " ● " } ?? ""
        let icon = switch message.flag {
        case .error: "❌"
        case .warning: "⚠️"
        case .info: "ℹ️"
        case .debug: "🔨"
        default: "⚙️"
        }
        let location = "\(timestamp)\(message.fileName) ● \(message.line) ● \(icon)"
        return "[\(location)] \(message.function ?? "(null)") ● \(message.message)"
    }

    // MARK: Private

    private let dateFormatter: DateFormatter?
}

func log(
    _ message: @autoclosure () -> String,
    file: StaticString = #file,
    function: StaticString = #function,
    line: UInt = #line
) {
    DDLogVerbose(
        message(), level: AppLog.level, file: file, function: function, line: line,
        asynchronous: AppLog.asynchronous, ddlog: AppLog.logger
    )
}

func logInfo(
    _ message: @autoclosure () -> String,
    file: StaticString = #file,
    function: StaticString = #function,
    line: UInt = #line
) {
    DDLogInfo(
        message(), level: AppLog.level, file: file, function: function, line: line,
        asynchronous: AppLog.asynchronous, ddlog: AppLog.logger
    )
}

func logWarn(
    _ message: @autoclosure () -> String,
    file: StaticString = #file,
    function: StaticString = #function,
    line: UInt = #line
) {
    DDLogWarn(
        message(), level: AppLog.level, file: file, function: function, line: line,
        asynchronous: AppLog.asynchronous, ddlog: AppLog.logger
    )
}

func logError(
    _ message: @autoclosure () -> String,
    file: StaticString = #file,
    function: StaticString = #function,
    line: UInt = #line
) {
    DDLogError(
        message(), level: AppLog.level, file: file, function: function, line: line,
        asynchronous: AppLog.asynchronous, ddlog: AppLog.logger
    )
}
