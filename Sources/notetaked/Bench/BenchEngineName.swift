import ArgumentParser

enum BenchEngineName: String, CaseIterable, Sendable {
    case sFast = "s-fast"
    case sPrecise = "s-precise"
    case dictation
    case sBatch = "s-batch"
    case sfOnDevice = "sf-ondevice"

    static func parse(_ list: String) throws -> [BenchEngineName] {
        let names = list.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        var engines: [BenchEngineName] = []
        for name in names {
            guard let engine = BenchEngineName(rawValue: name) else {
                let known = allCases.map(\.rawValue).joined(separator: ", ")
                throw ValidationError("unknown engine \"\(name)\" (known: \(known))")
            }
            guard !engines.contains(engine) else {
                throw ValidationError("engine \"\(name)\" is listed twice")
            }
            engines.append(engine)
        }
        return engines
    }
}
