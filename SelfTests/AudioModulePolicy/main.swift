// Standalone policy test. No app process, production preferences or audio devices.
func assertPolicy(_ label: String, preference: Bool?, available: Bool, lost: Bool = false,
                  wasEnabled: Bool = false, permission: Bool = true, expected: Bool, revoke: Bool = false) {
    let outcome = AudioModulePolicy.resolve(preference: preference, hasEndpoint: available,
                                             lostEndpoint: lost, wasEnabled: wasEnabled, microphoneAuthorized: permission)
    precondition(outcome.enabled == expected && outcome.revokePreference == revoke, label)
}
assertPolicy("fresh install without BlackHole", preference: nil, available: false, expected: false)
assertPolicy("fresh install stays off even if BlackHole was already installed", preference: nil, available: true, expected: false)
assertPolicy("honor explicit off", preference: false, available: true, expected: false)
assertPolicy("prior on cannot use a missing driver", preference: true, available: false, expected: false)
assertPolicy("missing driver revokes an enabled bridge", preference: nil, available: false, lost: true,
             wasEnabled: true, expected: false, revoke: true)
assertPolicy("replacement device cannot inherit a live bridge", preference: true, available: true, lost: true,
             wasEnabled: true, expected: false, revoke: true)
assertPolicy("reinstall honors revocation", preference: false, available: true, expected: false)
assertPolicy("explicit enable after reinstall", preference: true, available: true, expected: true)
assertPolicy("manual stop clears the cached endpoint without a driver fault", preference: false, available: false,
             lost: true, wasEnabled: true, expected: false, revoke: false)
assertPolicy("new identity awaits microphone permission", preference: true, available: true, permission: false, expected: false)
assertPolicy("denied permission cannot restore a migrated enabled bridge", preference: true, available: true, wasEnabled: true, permission: false, expected: false)
assertPolicy("allowed identity may restore explicit consent", preference: true, available: true, permission: true, expected: true)
print("PASS: 12 audio dependency and current-identity authorization policy cases")
