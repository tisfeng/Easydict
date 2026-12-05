//
//  CLIEnvironment.swift
//  Easydict
//

enum CLIEnvironment {
    /// Merges colon-separated paths in order, dropping duplicate and empty entries.
    static func mergePathEntries(_ inherited: String?, _ loginShell: String?) -> String {
        var seen = Set<String>()
        var result: [String] = []
        for source in [inherited, loginShell] {
            guard let source else { continue }
            for entry in source.split(separator: ":") {
                let path = String(entry)
                if seen.insert(path).inserted {
                    result.append(path)
                }
            }
        }
        return result.joined(separator: ":")
    }
}
