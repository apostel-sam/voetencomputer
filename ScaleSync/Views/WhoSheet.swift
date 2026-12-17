//
//  WhoSheet.swift
//  ScaleSync
//
//  "Who was that?": a weigh-in neither the scale nor the weight matching
//  could place. Each person is a pair of feet drawn to size; a visitor can be
//  kept as a guest, who never goes to Apple Health.
//
//  The same sheet corrects a reading that landed on the wrong person ("Whose
//  was this?"): move it to someone else, or delete it. Either decision is
//  remembered, so the scale's re-sends and the other phones follow it.
//

import SwiftUI
import SwiftData

struct WhoSheet: View {
    let measurement: ScaleMeasurement

    @EnvironmentObject var health: HealthSync
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @AppStorage("myUserSlot") private var myUserSlot = 0
    @AppStorage(UserProfiles.defaultsKey) private var userNamesJSON = "{}"

    @Query(sort: \ScaleMeasurement.date, order: .reverse)
    private var measurements: [ScaleMeasurement]

    private enum Choice: Hashable { case slot(Int), guest }
    @State private var choice: Choice

    init(measurement: ScaleMeasurement) {
        self.measurement = measurement
        _choice = State(initialValue: measurement.userId > 0 ? .slot(measurement.userId) : .guest)
    }

    /// The reading is already someone's; this is a correction.
    private var isAssigned: Bool { measurement.userId > 0 }

    private var currentName: String {
        UserProfiles.displayName(slot: measurement.userId, json: userNamesJSON)
    }
    @State private var guestName = ""
    @State private var confirmDelete = false
    @FocusState private var nameFocused: Bool

    /// Profiles worth offering: named ones, ones with history, guests, and
    /// always this phone's own profile (listed first).
    private var people: [(slot: Int, last: Double?)] {
        let named = Set(UserProfiles.decode(userNamesJSON).keys)
        let withHistory = Set(measurements.lazy.filter { $0.userId > 0 }.map(\.userId))
        let slots = named.union(withHistory).union(myUserSlot > 0 ? [myUserSlot] : [])
            .union(isAssigned ? [measurement.userId] : [])
            .filter { $0 > 0 }
            .sorted { ($0 == myUserSlot ? 0 : $0) < ($1 == myUserSlot ? 0 : $1) }
        return slots.map { slot in
            (slot, measurements.first { $0.userId == slot && $0.weightKg > 0 }?.weightKg)
        }
    }

    private var heaviest: Double {
        max(people.compactMap(\.last).max() ?? measurement.weightKg, measurement.weightKg, 1)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .bottom) {
                        Text(isAssigned ? "Whose was this?" : "Who was that?").font(.screenTitle).tracking(-0.6)
                        Spacer()
                        FeetGlyph(dotted: true).frame(width: feetSize(measurement.weightKg) + 8)
                    }
                    Text(explanation)
                        .font(.body)
                        .foregroundStyle(.ink2)
                        .padding(.top, Space.s)

                    VStack(spacing: 0) {
                        ForEach(people, id: \.slot) { person in
                            choiceRow(.slot(person.slot)) {
                                FeetGlyph(dotted: Household.isGuest(person.slot))
                                    .frame(width: feetSize(person.last ?? heaviest))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(UserProfiles.displayName(slot: person.slot, json: userNamesJSON))
                                        .font(.system(.body, design: .rounded, weight: .semibold))
                                    if let last = person.last {
                                        Text("last \(Units.weightString(last))")
                                            .font(.subheadline.weight(.medium)).foregroundStyle(.ink2)
                                            .monospacedDigit()
                                    }
                                }
                            }
                        }
                        choiceRow(.guest) {
                            FeetGlyph(dotted: true).frame(width: feetSize(measurement.weightKg))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("A guest called").font(.subheadline.weight(.medium)).foregroundStyle(.ink2)
                                TextField("Name", text: $guestName)
                                    .font(.system(.body, design: .rounded, weight: .semibold))
                                    .focused($nameFocused)
                                    .submitLabel(.done)
                                    .padding(.bottom, 2)
                                    .overlay(alignment: .bottom) {
                                        Rectangle().fill(Color.crayon).frame(height: 2)
                                    }
                            }
                        }
                        Hairline()
                    }
                    .padding(.top, Space.xl)

                    VStack(spacing: 6) {
                        Button(primaryTitle) { save() }
                            .buttonStyle(CrayonButtonStyle())
                            .disabled(choice == .guest && guestName.trimmingCharacters(in: .whitespaces).isEmpty
                                      || choice == .slot(measurement.userId))
                        Button(isAssigned ? "Delete this reading" : "Not one of us") { confirmDelete = true }
                            .font(.system(.body, design: .rounded, weight: .semibold))
                            .foregroundStyle(.ink)
                            .frame(minHeight: 44)
                        Text("Guests never go to Apple Health.")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.ink2)
                    }
                    .padding(.top, Space.xl)
                }
                .padding(.horizontal, Space.margin)
                .padding(.vertical, Space.l)
            }
            .background(Color.raised)
            .confirmationDialog("Delete this weigh-in?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete \(Units.weightString(measurement.weightKg))", role: .destructive) {
                    Readings.delete(measurement, context: context, health: health)
                    dismiss()
                }
            } message: {
                Text("It goes from this phone, from Apple Health and from the household's other phones. When the scale sends it again, it's ignored.")
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color.raised)
        .sensoryFeedback(.selection, trigger: choice)
    }

    private var explanation: String {
        let weight = Units.weightString(measurement.weightKg).replacingOccurrences(of: " ", with: "\u{00A0}")
        let when = "\(Say.dayReference(measurement.date, relativeTo: .now)) at \(measurement.date.formatted(date: .omitted, time: .shortened))"
        if isAssigned {
            return "\(weight) \(when) is under \(currentName). If it was someone else, pick who; if it was nobody in the household, delete it."
        }
        return "Someone weighed \(weight) \(when). The scale didn't know them, and nobody here is within \(Int(ProfileMatcher.toleranceKg))\u{00A0}kg."
    }

    private var primaryTitle: String {
        switch choice {
        case .slot(let slot) where isAssigned:
            return slot == measurement.userId
                ? "It was \(currentName)"
                : "Move to \(UserProfiles.displayName(slot: slot, json: userNamesJSON))"
        case .slot(let slot): return "This was \(UserProfiles.displayName(slot: slot, json: userNamesJSON))"
        case .guest:
            let name = guestName.trimmingCharacters(in: .whitespaces)
            if isAssigned { return name.isEmpty ? "Move to a guest" : "Move to \(name) (guest)" }
            return name.isEmpty ? "Keep as a guest" : "Keep as \(name) (guest)"
        }
    }

    /// Feet drawn to size: the heaviest person gets 44pt, a child about half.
    private func feetSize(_ kg: Double) -> CGFloat {
        CGFloat(22 + 22 * min(1, kg / heaviest))
    }

    private func choiceRow<Content: View>(_ value: Choice, @ViewBuilder content: () -> Content) -> some View {
        Button {
            choice = value
            if value == .guest { nameFocused = true }
        } label: {
            HStack(spacing: Space.l) {
                content()
                Spacer(minLength: 0)
                Circle()
                    .strokeBorder(choice == value ? Color.crayon : Color.rule, lineWidth: 2.5)
                    .overlay(Circle().fill(choice == value ? Color.crayon : .clear).padding(7))
                    .frame(width: 26, height: 26)
            }
            .foregroundStyle(.ink)
            .frame(minHeight: 72)
            .overlay(alignment: .top) { Hairline() }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(choice == value ? .isSelected : [])
    }

    private func save() {
        let slot: Int
        switch choice {
        case .slot(let s): slot = s
        case .guest:
            slot = Household.addGuest(named: guestName.trimmingCharacters(in: .whitespaces), json: &userNamesJSON)
        }
        assign(to: slot)
        dismiss()
    }

    /// Move a weigh-in to a profile, and remember it: the scale re-sends it
    /// and the other phones pass it on.
    private func assign(to slot: Int) {
        Readings.move(measurement, to: slot, context: context, health: health)
    }
}

/// Steps to make the scale recognise someone again, shown right after a
/// weigh-in it couldn't assign, or from Household › Teach it again.
struct RecognitionHelpSheet: View {
    let slot: Int
    /// nil when it's this phone's own profile ("you").
    let name: String?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let steps = [
            "Tap the middle of the scale with your foot until it shows 0.00.",
            "Press SET, choose P\(slot) with ▲ ▼, then press SET.",
            "Press SET three more times to confirm gender, height and age. Correct the age if it has changed.",
            "Step on barefoot and stand still.",
        ]
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.l) {
                    ScaleGlyph(lineWidth: 3).frame(width: 64)
                    Text(name.map { "The scale only measured \($0)'s weight. That's saved, but body composition needs the scale to recognise who's standing on it." }
                         ?? "The scale only measured your weight. That's saved, but body composition needs the scale to recognise you.")
                        .font(.body)
                    ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                        HStack(alignment: .firstTextBaseline, spacing: Space.m) {
                            Text("\(index + 1)")
                                .font(.system(.subheadline, design: .rounded, weight: .bold))
                                .monospacedDigit()
                                .foregroundStyle(.crayon)
                                .frame(width: 28, height: 28)
                                .background(Circle().strokeBorder(Color.crayon, lineWidth: 2))
                            Text(step).font(.body)
                        }
                    }
                }
                .padding(.horizontal, Space.margin)
                .padding(.vertical, Space.l)
            }
            .background(Color.raised)
            .navigationTitle(name.map { "\($0) wasn't recognised" } ?? "Teach the scale again")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
