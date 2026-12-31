import ApplicationServices
import Testing
@testable import WeftPlatform

// An app asked for its notifications while it is still launching.

@Test func aBusyAppIsAskedAgainAndAFinalAnswerIsNot() {
    #expect(ObserverSet.retryable(.cannotComplete))
    #expect(ObserverSet.retryable(.invalidUIElement))
    #expect(!ObserverSet.retryable(.success))
    #expect(!ObserverSet.retryable(.notificationAlreadyRegistered))
    #expect(!ObserverSet.retryable(.notificationUnsupported))
}

/// Quick at first, for an app that needs a moment; long enough in all for one
/// that takes twenty seconds to launch; and it ends.
@Test func retriesBackOffAndStop() {
    let delays = (0..<20).compactMap(ObserverSet.retryDelay(afterTry:))
    #expect(delays.first == 0.1)
    #expect(zip(delays, delays.dropFirst()).allSatisfy { $0 < $1 })
    #expect(delays.reduce(0, +) > 20 && delays.reduce(0, +) < 30)
    #expect(ObserverSet.retryDelay(afterTry: 8) == nil)
}

@Test func theCheapWindowListAgreesWithTheFullOne() {
    let info = CGWindowListCopyWindowInfo(
        [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
    ) as? [[String: Any]] ?? []
    let full = Set(info.compactMap { ($0[kCGWindowNumber as String] as? Int).map(UInt32.init) })
    // Windows come and go between the two reads; almost all must match.
    #expect(WorldReader.onScreenWindowIDs().symmetricDifference(full).count <= 2)
}
