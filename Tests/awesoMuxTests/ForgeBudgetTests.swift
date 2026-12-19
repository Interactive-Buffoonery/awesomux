import Foundation
import Testing

@testable import awesoMux

struct ForgeBudgetTests {
    @Test func throttleUsesLaterProviderDeadline() {
        let now = Date(timeIntervalSince1970: 1_000)
        let quota = ForgeBudgetQuota(
            headers: ["Retry-After": "60", "X-RateLimit-Reset": "1120"],
            now: now
        )

        #expect(quota.throttleDeadline == Date(timeIntervalSince1970: 1_120))
    }
}
