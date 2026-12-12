import Synchronization

// Only linked into tests using synthetic IMK clients or in-process NSTextViews.
// A locked desktop must not change the simulated input field. The app and
// HostCheck always use the actual system state.
let mockSecureInput = Mutex(false)
func IsSecureEventInputEnabled() -> Bool { mockSecureInput.withLock { $0 } }
