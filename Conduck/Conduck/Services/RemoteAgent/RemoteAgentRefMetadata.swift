// SPDX-License-Identifier: Apache-2.0

// Conduck
// RemoteAgentRefMetadata.swift
//
// One resolver for the display identity of a
// `RemoteAgentRef` (built-in or custom), reused by every surface — the
// per-conversation pickers, the Settings list, the Watch badge/Ask chooser,
// and the CarPlay gateway switcher — so built-in-vs-custom labeling is never
// re-derived per call site. Plus the badge color palette, and the one rule
// deciding whether a conversation list shows badges at all
// (`shouldShowBadges`) — it lives beside the monogram it depends on, because
// "should the list badge" and "can this ref render a badge" must never drift
// apart on any of the five list surfaces.
//
// TWO name forms, and the choice belongs to the SURFACE, not the caller's
// convenience. `displayName` is the full one — iPhone, iPad, Mac.
// `shortDisplayName` is bounded by `shortDisplayNameLimit` and is what the
// narrow and SPOKEN surfaces use: the wrist, the wheel, a notification title.
// The budget's derivation sits on the constant.
//
// Shared by the app AND Watch targets (Approach A membership exception) — the
// Watch list applies the identical rule, so a new file would be the wrong home
// for it (it would silently miss the Watch target).

import Dispatch
import Observation
import SwiftUI

/// Stores the App Group copy of built-in names. Read the stored value on every
/// access so a fresh process sees it immediately. Observation tracks changes
/// made by the settings owner in this process without making UI reads async.
nonisolated final class BuiltinGatewayDisplayNames: Observable, Sendable {
    static let shared = BuiltinGatewayDisplayNames(defaults: SettingsDependencies.processDefault.defaults)
    private let defaults: any DefaultsStore
    private let registrar = ObservationRegistrar()

    init(defaults: any DefaultsStore) {
        self.defaults = defaults
    }

    subscript(backend: RemoteAgentBackend) -> String? {
        registrar.access(self, keyPath: \.[backend])
        return RemoteAgentRefMetadata.normalizedBuiltinName(
            defaults.string(forKey: Constants.remoteAgentDisplayNameKey(for: backend)), for: backend
        )
    }

    @discardableResult
    func set(_ name: String?, for backend: RemoteAgentBackend) -> Bool {
        let key = Constants.remoteAgentDisplayNameKey(for: backend)
        if let name = RemoteAgentRefMetadata.normalizedBuiltinName(name, for: backend) {
            guard defaults.string(forKey: key) != name else { return false }
            defaults.set(name, forKey: key)
        } else {
            guard defaults.object(forKey: key) != nil else { return false }
            defaults.removeObject(forKey: key)
        }
        DispatchQueue.main.async {
            self.registrar.withMutation(of: self, keyPath: \.[backend]) {}
        }
        return true
    }
}

/// Display identity only. The backend enum still owns the provider brand and
/// has no dependency on settings.
enum RemoteAgentRefMetadata {

    /// The label a custom gateway carries when its own name is unavailable —
    /// a deleted, forgotten or not-yet-synced roster entry. One definition, so
    /// "no name we can show" reads identically whether the entry is missing
    /// outright or present only as a retired badge.
    static var genericCustomName: String { String(localized: "Custom gateway", bundle: AppLocalization.bundle, locale: AppLocalization.locale) }

    /// The user-facing gateway name, with the built-in brand or a generic
    /// custom label as the fallback when the connection has no saved name.
    static func displayName(
        for ref: RemoteAgentRef, customs: [CustomGateway],
        builtinNames: BuiltinGatewayDisplayNames = .shared
    ) -> String {
        switch ref {
        case .builtin(let backend):
            return builtinNames[backend] ?? backend.displayName
        case .custom(let id):
            return customs.first(where: { $0.id == id })?.name ?? genericCustomName
        }
    }

    nonisolated static let connectionNameLimit = 40

    nonisolated static func normalizedBuiltinName(_ input: String?, for backend: RemoteAgentBackend) -> String? {
        guard let input else { return nil }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !containsDisplayControls(input) else { return nil }
        let name = String(trimmed.prefix(connectionNameLimit)).trimmingCharacters(in: .whitespacesAndNewlines)
        return name == backend.displayName ? nil : name
    }

    /// Restrict rendering controls while preserving names in any script.
    nonisolated static func containsDisplayControls(_ name: String) -> Bool {
        name.unicodeScalars.contains { scalar in
            switch scalar.value {
            // C0, DEL, C1, bidi controls, and line/paragraph separators.
            case 0x00...0x1F, 0x7F...0x9F, 0x061C, 0x200E...0x200F,
                 0x2028...0x202E, 0x2066...0x2069:
                return true
            default:
                return false
            }
        }
    }

    // MARK: - The short display form (narrow + spoken surfaces)

    /// The character budget for a name a NARROW or SPOKEN surface renders.
    ///
    /// Derived from the two measurements that bound those surfaces, not chosen
    /// for looks. A custom gateway's name is capped at 40 characters when it is
    /// saved (`SettingsViewModel.saveRemoteAgentConfig`), and the Watch in-thread
    /// error banner holds ROUGHLY 38 characters over its two lines — measured
    /// on-device and recorded in `ErrorSurfaceDriftGuardTests`, where three
    /// certificate verdicts at 101/124/129 characters are on record as having
    /// clipped inside it. So a sentence that names its instance — "Couldn't
    /// reach X." — is 18 characters of frame plus the name: at 40 it overflows
    /// the banner outright, at 16 it fits. That is the whole derivation.
    ///
    /// The budget also protects the SPOKEN lane, where the failure is different
    /// and worse: CarPlay reads error copy aloud through TTS at the wheel, and
    /// every character is time a driver spends listening. A name is the one part
    /// of that sentence Conduck does not write, so it is the one part that has to
    /// be bounded.
    nonisolated static let shortDisplayNameLimit = 16

    /// The user-facing gateway name, bounded by `shortDisplayNameLimit`.
    ///
    /// Use this on the wrist, at the wheel, and in a notification title. Use
    /// `displayName` on iPhone, iPad and Mac, where the layout can hold a name in
    /// full and truncating one would be a loss for nothing.
    ///
    /// Uses the saved name when present. A built-in falls back to its brand.
    /// A custom falls back to its monogram, then to the generic label.
    static func shortDisplayName(
        for ref: RemoteAgentRef, customs: [CustomGateway],
        builtinNames: BuiltinGatewayDisplayNames = .shared
    ) -> String {
        switch ref {
        case .builtin(let backend):
            return builtinNames[backend].map(truncatedToShortLimit) ?? backend.shortDisplayName
        case .custom(let id):
            let name = (customs.first(where: { $0.id == id })?.name ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                let monogram = monogram(for: ref, customs: customs)
                return monogram.isEmpty ? genericCustomName : monogram
            }
            return truncatedToShortLimit(name)
        }
    }

    /// Cut a name down to `shortDisplayNameLimit`, ellipsis included in the
    /// budget so the RESULT is what fits, not the input.
    ///
    /// A hard cut, not a word-boundary one. Custom names are frequently
    /// hostname-shaped (`hermes-vps-01-frankfurt`) with no word boundary to find,
    /// and a rule that sometimes trims to a word and sometimes does not gives two
    /// different answers for names that differ by one character — which on a
    /// surface the user compares two gateways on is worse than a predictable cut.
    /// Trailing separators are dropped so the result never reads "hermes-vps-…".
    nonisolated static func truncatedToShortLimit(_ name: String) -> String {
        guard name.count > shortDisplayNameLimit else { return name }
        let head = name.prefix(shortDisplayNameLimit - 1)
        let trimmed = String(head).replacingOccurrences(
            of: #"[\s\-_.,;:/]+$"#, with: "", options: .regularExpression)
        // A name made ENTIRELY of separators past the cut would trim to nothing;
        // fall back to the untrimmed head so the form always carries characters.
        return (trimmed.isEmpty ? String(head) : trimmed) + "…"
    }

    /// The badge monogram. Use the saved name when it yields a monogram, or
    /// the provider short code. Customs may also supply an explicit monogram.
    static func monogram(
        for ref: RemoteAgentRef, customs: [CustomGateway],
        builtinNames: BuiltinGatewayDisplayNames = .shared
    ) -> String {
        switch ref {
        case .builtin(let backend):
            if let name = builtinNames[backend] {
                let derived = deriveMonogram(from: name)
                if !derived.isEmpty { return String(derived.prefix(2)) }
            }
            return backend.shortCode
        case .custom(let id):
            guard let gateway = customs.first(where: { $0.id == id }) else { return "" }
            if let monogram = gateway.monogram, !monogram.isEmpty { return monogram }
            return deriveMonogram(from: gateway.name)
        }
    }

    /// Derive a 1–2 char uppercased monogram from a gateway name (first two
    /// alphanumerics; empty when the name has none).
    static func deriveMonogram(from name: String) -> String {
        let alphanumerics = name.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        return String(String.UnicodeScalarView(alphanumerics.prefix(2))).uppercased()
    }

    /// Whether a conversation LIST should render per-row gateway badges: true
    /// once the list can display TWO distinct gateway identities.
    ///
    /// The count spans the CONFIGURED set UNION the gateways the listed
    /// conversations were created with — not the configured set alone. A
    /// conversation stays bound to the gateway that created it
    /// (`Conversation.backend`), and forgetting that gateway does not merge it
    /// with the others; asking only "how many gateways are set up right now"
    /// blanks the badge on a mixed history the moment the user is down to one
    /// live gateway, which is exactly when the rows are hardest to tell apart.
    ///
    /// Two details are load-bearing:
    /// - Dedup by REF, never by monogram. Two gateways can carry the same
    ///   letters; they are still two identities and still two colors.
    /// - A ref that resolves to NO monogram does not count. `GatewayBadge`
    ///   renders `EmptyView` for one (a forgotten custom, whose roster entry is
    ///   gone), so counting it could switch badges on for a list that then
    ///   shows a single badge beside a blank gap — worse than showing none.
    ///
    /// Callers pass the same roster they hand the badge, so "can it render"
    /// here and "did it render" there are the same question. Single-gateway
    /// setups keep a badge-free list.
    ///
    /// This governs the BADGE only. The gateway pickers and switchers gate on
    /// `configuredRefs.count >= 2` for an unrelated reason — you cannot switch
    /// to a gateway you have forgotten — and that gate stays as it is.
    static func shouldShowBadges(
        configured: [RemoteAgentRef],
        conversationBackends: some Sequence<String>,
        customs: [CustomGateway]
    ) -> Bool {
        var identities: Set<RemoteAgentRef> = []
        for ref in configured where !monogram(for: ref, customs: customs).isEmpty {
            identities.insert(ref)
            if identities.count >= 2 { return true }
        }
        // Bails at the second identity — which the SINGLE-gateway case never
        // reaches, so that case scans the whole array every time. That is the
        // common case, so callers resolve this ONCE per list build; evaluating
        // it per row makes the scan quadratic in the number of conversations.
        for raw in conversationBackends {
            guard let ref = RemoteAgentRef(rawString: raw),
                  !monogram(for: ref, customs: customs).isEmpty
            else { continue }
            identities.insert(ref)
            if identities.count >= 2 { return true }
        }
        return false
    }
}

/// The fixed badge color palette. Built-ins have reserved colors held OUTSIDE
/// `customPalette` (OpenClaw = orange, Hermes = teal, OpenRouter = slate), so a
/// custom — auto-assigned the next unused `customPalette` entry at create time
/// — can never share a hue with a built-in. Two gateways never share a color,
/// and every one is legible on a black watch face. The stored `colorID` is a
/// stable key into this map — NOT a hashed/derived value — so the swatch is
/// deterministic and editable.
enum RemoteAgentBadgePalette {
    /// Built-in reserved colors (unchanged from the prior Watch badge tints).
    static let openclaw = Color.orange
    static let hermes = Color.teal
    /// OpenRouter (hosted-model backend) reserved badge tint — a neutral slate
    /// (#64748B) held OUTSIDE `customPalette` (like orange/teal), so it can
    /// never collide with a custom gateway's auto-assigned hue. INVARIANT:
    /// every built-in reserved color stays disjoint from `customPalette` —
    /// asserted in `ShareTargetsSnapshotWriterColorTests`.
    static let openrouter = Color(red: 100 / 255, green: 116 / 255, blue: 139 / 255)

    /// Ordered custom palette (Apple system colors, legible on black).
    /// `colorID` strings are LOCKED (persisted in the registry) — append,
    /// never reorder/rename.
    static let customPalette: [(id: String, color: Color)] = [
        ("indigo", .indigo),
        ("pink", .pink),
        ("green", .green),
        ("mint", .mint),
        ("blue", .blue),
        ("purple", .purple),
        ("brown", .brown),
        ("cyan", .cyan),
    ]

    /// Resolve a `colorID` to a Color; unknown / nil id → first custom slot.
    static func color(forID id: String?) -> Color {
        guard let id, let entry = customPalette.first(where: { $0.id == id }) else {
            return customPalette[0].color
        }
        return entry.color
    }

    /// The badge color for a ref. Built-ins use their reserved hue; customs
    /// use their assigned `colorID` (falling back to the first slot).
    static func color(for ref: RemoteAgentRef, customs: [CustomGateway]) -> Color {
        switch ref {
        case .builtin(let backend):
            switch backend {
            case .openclaw: return openclaw
            case .hermes: return hermes
            case .openrouter: return openrouter
            }
        case .custom(let id):
            return color(forID: customs.first(where: { $0.id == id })?.colorID)
        }
    }

    /// Pick the next unused custom palette id given the colors already taken by
    /// existing customs. Wraps to the first slot once all `customPalette` slots
    /// are used. Several gateways can share the same badge color.
    static func nextUnusedID(existing: [String]) -> String {
        let used = Set(existing)
        return customPalette.first(where: { !used.contains($0.id) })?.id ?? customPalette[0].id
    }
}
