import AnycastKit
import Foundation

/// `GET /api/v2/me` reader shared by the Settings account rows, the Membership
/// page, and the transcript refusal path. Nil when the request fails or
/// answers unauthorized (callers decide whether that escalates; none of them
/// do).
@MainActor
enum AccountRemaining {

    static func fetch(context: UIContext) async -> Int? {
        #if DEBUG
        if let state = PlusDebug.state { return state.remaining }
        #endif
        return await fetchProfile(context: context)?.quota.remaining
    }

    static func fetchProfile(context: UIContext) async -> V2MeProfile? {
        #if DEBUG
        if let state = PlusDebug.state {
            let isPlus = state.isSubscribed
            let total = isPlus ? AccountPageModel.plusTotal : AccountPageModel.freeTotal
            let remaining = state.remaining ?? total
            return V2MeProfile(
                uid: "debug",
                plan: isPlus ? .plus : .free,
                plusExpiredAt: nil,
                quota: V2Quota(
                    unit: "episode",
                    window: isPlus ? .monthly : .lifetime,
                    total: total,
                    used: max(0, total - remaining),
                    remaining: remaining,
                    resetAt: nil
                )
            )
        }
        #endif
        guard let result = try? await context.api.getMeV2(),
              case .profile(let profile) = result
        else {
            return nil
        }
        return profile
    }
}
