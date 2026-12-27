/// Policy only. A detected route is not authorization to write the system's default input.
enum AudioModulePolicy {
    static func resolve(preference: Bool?, hasEndpoint: Bool, lostEndpoint: Bool,
                        wasEnabled: Bool, microphoneAuthorized: Bool) -> (enabled: Bool, revokePreference: Bool) {
        // Deliberate stop also clears the cached endpoint, but it is not a route failure.
        if preference == false { return (false, false) }
        if lostEndpoint && wasEnabled { return (false, true) }
        guard microphoneAuthorized else { return (false, false) }
        return (hasEndpoint && (preference == true), false)
    }
}
