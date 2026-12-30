// SPDX-License-Identifier: Apache-2.0

// Counts distinct UTC days of main-app use, locally and separately from Usage
// history. After three days, the app may ask once. Only a recorded automatic
// attempt can earn one more request after 120 days and ten new active days.
// A manual review handoff permanently retires automatic requests.

import Foundation

@MainActor
final class AppReviewUsage {
    static let shared = AppReviewUsage()
    private static let storageKey = "appReview.usage.v1"
    private static let requiredDays = 3
    private static let additionalDays = 10
    private static let minimumInterval: TimeInterval = 120 * 86_400
    private let defaults: any DefaultsStore

    // Keep the original key, fields and hasRequested bit intact on downgrade.
    // Old true values mix manual taps with automatic attempts, so without the
    // explicit follow-up record they must stay retired on upgrade.
    private nonisolated struct State: Codable {
        var lastActiveDay: Int?
        var activeDayCount = 0
        var hasRequested = false
        var followUp: FollowUp?
    }

    private nonisolated struct FollowUp: Codable {
        let firstRequestAt: Date
        var newActiveDays = 0
    }

    init(dependencies: SettingsDependencies = .processDefault) {
        defaults = dependencies.defaults
    }

    var isEligible: Bool { isEligible(now: Date()) }

    func isEligible(now: Date) -> Bool {
        isEligible(readState(), now: now)
    }

    private func isEligible(_ state: State, now: Date) -> Bool {
        guard let day = Self.utcDay(now), let last = state.lastActiveDay, day >= last else { return false }
        if let followUp = state.followUp {
            return followUp.newActiveDays == Self.additionalDays
                && now.timeIntervalSince(followUp.firstRequestAt) >= Self.minimumInterval
        }
        return !state.hasRequested && state.activeDayCount == Self.requiredDays
    }

    private static func utcDay(_ date: Date) -> Int? {
        let day = floor(date.timeIntervalSince1970 / 86_400)
        guard day.isFinite, day >= 0, day < Double(Int.max) else { return nil }
        return Int(day)
    }

    func recordActiveDay(now: Date = Date()) {
        guard let day = Self.utcDay(now) else { return }
        var state = readState()
        // An earlier clock/date must not manufacture another active day.
        guard state.lastActiveDay.map({ day > $0 }) ?? true else { return }
        if var followUp = state.followUp {
            followUp.newActiveDays = min(followUp.newActiveDays + 1, Self.additionalDays)
            state.followUp = followUp
        } else {
            guard !state.hasRequested else { return }
            state.activeDayCount = min(state.activeDayCount + 1, Self.requiredDays)
        }
        state.lastActiveDay = day
        persist(state)
    }

    /// Call immediately before StoreKit. A native request has no observable
    /// result, so an attempt is consumed even when Apple shows nothing.
    func claimRequest(now: Date = Date()) -> Bool {
        var state = readState()
        guard isEligible(state, now: now) else { return false }
        // A quiet interval can cross midnight. Count only days after the
        // actual request, even if the last foreground visit started earlier.
        state.lastActiveDay = Self.utcDay(now)
        state.followUp = state.hasRequested ? nil : FollowUp(firstRequestAt: now)
        state.hasRequested = true
        return persist(state)
    }

    func suppressRequests() {
        var state = readState()
        guard !state.hasRequested || state.followUp != nil else { return }
        state.hasRequested = true
        state.followUp = nil
        persist(state)
    }

    private func readState() -> State {
        guard let raw = defaults.object(forKey: Self.storageKey) else { return State() }
        guard let data = raw as? Data,
              let state = try? JSONDecoder().decode(State.self, from: data),
              (0...Self.requiredDays).contains(state.activeDayCount),
              state.lastActiveDay.map({ $0 >= 0 && $0 < Int.max }) ?? true,
              (state.lastActiveDay == nil) == (state.activeDayCount == 0) else {
            // Unknown history must not reset the request budget.
            return State(hasRequested: true)
        }
        if let followUp = state.followUp {
            guard state.hasRequested, state.activeDayCount == Self.requiredDays,
                  let first = Self.utcDay(followUp.firstRequestAt), let last = state.lastActiveDay,
                  (0...Self.additionalDays).contains(followUp.newActiveDays),
                  last - first >= followUp.newActiveDays,
                  (first == last) == (followUp.newActiveDays == 0) else {
                return State(hasRequested: true)
            }
        }
        return state
    }

    @discardableResult
    private func persist(_ state: State) -> Bool {
        guard let data = try? JSONEncoder().encode(state) else { return false }
        defaults.set(data, forKey: Self.storageKey)
        return defaults.synchronize()
    }
}
