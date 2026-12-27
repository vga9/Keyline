/// Pure old-self-ID conversion. No runtime loading, input handling or file mutation.
enum PointerIdentityCompatibility {
    static let oldSelfIdentifier = "local.codex.vremoter.wechat"

    static func exclusions(_ identifiers: [String]) -> [String] {
        let old = oldSelfIdentifier
        let current = "local.keyline.mac"
        guard identifiers.contains(old) else { return identifiers }
        var result: [String] = []
        for identifier in identifiers {
            let value = identifier == old ? current : identifier
            if !result.contains(value) { result.append(value) }
        }
        return result
    }
}
