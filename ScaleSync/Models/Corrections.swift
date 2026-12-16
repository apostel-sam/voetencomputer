//
//  Corrections.swift
//  ScaleSync
//
//  What the household decided about a weigh-in after the fact: whose it
//  really was, or that it was nobody's (the cat).
//
//  Deleting or moving the row alone isn't enough. The scale re-sends every
//  weigh-in it has stored on each connection, and a linked phone passes on
//  what it has, so without a memory of the decision the reading would come
//  straight back under the old name. Every way a reading arrives (the scale,
//  another phone) checks here first, and the decisions themselves travel to
//  the other phones with the readings.
//

import Foundation
import SwiftData

nonisolated enum Corrections {
    static let defaultsKey = "readingCorrections"

    /// The target of a deleted reading.
    static let deleted = -1

    /// Readings within this much of the remembered weight are the same
    /// weigh-in (the scale reports 0,05 kg steps; a re-send is identical).
    static let weightTolerance = 0.15

    struct Entry: Codable, Equatable {
        /// The weight of the weigh-in, kg.
        var w: Double
        /// Whose it is: a profile, a guest, or `deleted`.
        var u: Int
        /// When the decision was made (seconds since 1970). The newest
        /// decision wins when two phones disagree.
        var d: Double
    }

    /// The minute of a weigh-in, as `ScaleMeasurement.makeKey` rounds it.
    static func minute(_ date: Date) -> Int {
        Int(date.timeIntervalSince1970 / 60)
    }

    static func all() -> [Int: Entry] {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let raw = try? JSONDecoder().decode([String: Entry].self, from: data) else { return [:] }
        return raw.reduce(into: [:]) { dict, item in
            if let m = Int(item.key) { dict[m] = item.value }
        }
    }

    private static func save(_ entries: [Int: Entry]) {
        let raw = entries.reduce(into: [String: Entry]()) { $0[String($1.key)] = $1.value }
        if let data = try? JSONEncoder().encode(raw) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }

    /// Where a weigh-in from this minute belongs, if someone decided.
    /// Without a weight (a body-composition frame) the minute alone decides.
    static func target(date: Date, weightKg: Double?) -> Int? {
        guard let entry = all()[minute(date)] else { return nil }
        if let weightKg, weightKg > 0, abs(entry.w - weightKg) > weightTolerance { return nil }
        return entry.u
    }

    static func record(date: Date, weightKg: Double, slot: Int, decided: Date = .now) {
        var entries = all()
        entries[minute(date)] = Entry(w: weightKg, u: slot, d: decided.timeIntervalSince1970)
        save(entries)
    }

    /// Store a decision another phone made, unless this phone decided more
    /// recently. True when it was taken.
    static func adopt(minute: Int, entry: Entry) -> Bool {
        var entries = all()
        if let mine = entries[minute], mine.d >= entry.d { return false }
        entries[minute] = entry
        save(entries)
        return true
    }
}

/// Changing who a stored reading belongs to, from the screens and from
/// decisions that arrive from another phone.
enum Readings {

    /// Move a reading to another profile or guest. The key encodes the
    /// profile, so it changes too; if that profile already has a row for
    /// this minute (body composition that arrived on its own, say) the two
    /// are merged. Whatever this phone wrote to Apple Health for the old
    /// key is taken out again.
    static func move(_ m: ScaleMeasurement, to slot: Int, context: ModelContext, health: HealthSync,
                     remember: Bool = true) {
        guard slot != m.userId else { return }
        if remember { Corrections.record(date: m.date, weightKg: m.weightKg, slot: slot) }
        let oldKey = m.key
        let newKey = ScaleMeasurement.makeKey(date: m.date, userId: slot)
        let existing = (try? context.fetch(FetchDescriptor<ScaleMeasurement>(
            predicate: #Predicate { $0.key == newKey })))?.first
        if let existing, existing !== m {
            if existing.weightKg <= 0 { existing.weightKg = m.weightKg }
            if existing.fatPercent == nil, m.fatPercent != nil {
                existing.fatPercent = m.fatPercent
                existing.waterPercent = m.waterPercent
                existing.musclePercent = m.musclePercent
                existing.boneKg = m.boneKg
                existing.kcal = m.kcal
            }
            existing.healthSynced = false
            context.delete(m)
        } else {
            m.userId = slot
            m.key = newKey
            m.healthSynced = false
        }
        try? context.save()
        health.removeSamples(keys: [oldKey])
        health.pushUnsynced(container: context.container)
    }

    /// Delete a reading for good: from this phone, from Apple Health, and
    /// (through the remembered decision) from the other phones and from the
    /// scale's next re-send.
    static func delete(_ m: ScaleMeasurement, context: ModelContext, health: HealthSync,
                       remember: Bool = true) {
        if remember { Corrections.record(date: m.date, weightKg: m.weightKg, slot: Corrections.deleted) }
        health.removeSamples(keys: [m.key])
        context.delete(m)
        try? context.save()
    }

    /// Carry out a decision that came from another phone on the readings
    /// this phone has from that minute. Guests are this phone's own business
    /// and are left alone. True when anything changed.
    @discardableResult
    static func apply(minute: Int, entry: Corrections.Entry, context: ModelContext, health: HealthSync) -> Bool {
        let start = Date(timeIntervalSince1970: Double(minute) * 60)
        let end = start.addingTimeInterval(60)
        let firstGuest = Household.firstGuestSlot
        let rows = (try? context.fetch(FetchDescriptor<ScaleMeasurement>(
            predicate: #Predicate { $0.date >= start && $0.date < end && $0.userId < firstGuest }))) ?? []
        var changed = false
        for row in rows where row.weightKg <= 0 || abs(row.weightKg - entry.w) <= Corrections.weightTolerance {
            if entry.u == Corrections.deleted || Household.isGuest(entry.u) {
                delete(row, context: context, health: health, remember: false)
                changed = true
            } else if row.userId != entry.u {
                move(row, to: entry.u, context: context, health: health, remember: false)
                changed = true
            }
        }
        return changed
    }

    /// Whether a weight is believable for someone whose weight around then
    /// was `usual`. A cat on a grown-up's profile isn't; a few kilos of
    /// holiday are.
    nonisolated static func plausible(_ weightKg: Double, usual: Double) -> Bool {
        abs(weightKg - usual) <= max(10, usual * 0.15)
    }
}
