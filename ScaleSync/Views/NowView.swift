//
//  NowView.swift
//  ScaleSync
//
//  The receipt you glance at after stepping off: did it land, and where is it
//  heading. Feet, the weight with how long ago it was, one sentence about the
//  trend with its line, the composition bar, and a line about the rest of the
//  household, all resting on the tab bar with the room left above them.
//  Nothing is said about Bluetooth or Apple Health unless something is wrong.
//
//  The signature, "Footprints" (DIRECTION.md › The signature): when a new
//  reading arrives the feet press in, the digits hunt like the scale's own
//  LCD and the number locks.
//

import SwiftUI
import SwiftData

struct NowView: View {
    @EnvironmentObject var scaleManager: ScaleManager
    @EnvironmentObject var health: HealthSync
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @AppStorage("myUserSlot") private var myUserSlot = 0
    @AppStorage(UserProfiles.defaultsKey) private var userNamesJSON = "{}"
    @AppStorage(Household.showEveryoneKey) private var showEveryone = false
    @AppStorage(RecognitionHelp.timestampKey) private var recognitionHelpAt = 0.0
    @AppStorage(RecognitionHelp.slotKey) private var recognitionHelpSlot = 0
    @AppStorage("celebratedKey") private var celebratedKey = ""
    @AppStorage("whoAskedKey") private var whoAskedKey = ""

    @Query(sort: \ScaleMeasurement.date, order: .reverse)
    private var measurements: [ScaleMeasurement]

    @State private var beat: Beat = .settled
    @State private var whoFor: ScaleMeasurement?
    @State private var footHaptic = 0
    @State private var lockHaptic = 0
    @State private var successHaptic = 0
    @State private var openBody = false

    /// The moments of the signature.
    enum Beat: Equatable {
        case settled
        case pressing(left: Bool, right: Bool)
        case hunting(String)
        case locked
    }

    // MARK: Data

    private func isMine(_ m: ScaleMeasurement) -> Bool {
        myUserSlot == 0 ? !Household.isGuest(m.userId) : m.userId == myUserSlot
    }

    private var mine: [ScaleMeasurement] { measurements.filter { isMine($0) && $0.weightKg > 0 } }
    private var latest: ScaleMeasurement? { mine.first }
    private var previous: ScaleMeasurement? { mine.dropFirst().first }

    /// Composition exists only when the scale recognised the person, so it
    /// can lag behind the latest weight. Show the most recent one there is.
    private var latestComposition: ScaleMeasurement? {
        measurements.first { isMine($0) && $0.fatPercent != nil && $0.weightKg > 0 }
    }

    /// The usual weight before `m`: the median of the five readings before it.
    private func usual(before m: ScaleMeasurement) -> Double? {
        let earlier = mine.drop(while: { $0.key != m.key }).dropFirst().prefix(5).map(\.weightKg).sorted()
        guard !earlier.isEmpty else { return nil }
        let mid = earlier.count / 2
        return earlier.count % 2 == 0 ? (earlier[mid - 1] + earlier[mid]) / 2 : earlier[mid]
    }

    /// The latest reading can't be this person's (the cat on the scale):
    /// ask about it right under the number.
    private func doubtful(_ m: ScaleMeasurement) -> Double? {
        guard let usual = usual(before: m), !Readings.plausible(m.weightKg, usual: usual) else { return nil }
        return usual
    }

    /// The newest weigh-in from the last week that neither the scale nor the
    /// weight matching could assign to anyone.
    private var unassigned: ScaleMeasurement? {
        guard myUserSlot > 0 else { return nil }
        let cutoff = Date.now.addingTimeInterval(-7 * 24 * 3600)
        return measurements.first {
            $0.userId == 0 && $0.source == "scale" && $0.weightKg > 0 && $0.date > cutoff
        }
    }

    /// Everyone else who stepped on in the last day, newest first, once each.
    private var othersToday: [ScaleMeasurement] {
        guard myUserSlot > 0 else { return [] }
        let cutoff = Date.now.addingTimeInterval(-24 * 3600)
        var seen = Set<Int>()
        return measurements.filter { m in
            m.userId > 0 && m.userId != myUserSlot && m.weightKg > 0 && m.date > cutoff
                && seen.insert(m.userId).inserted
        }
    }

    private var showRecognitionHelp: Binding<Bool> {
        Binding(
            get: {
                recognitionHelpAt > 0
                    && Date.now.timeIntervalSince1970 - recognitionHelpAt < RecognitionHelp.window
            },
            set: { if !$0 { recognitionHelpAt = 0 } }
        )
    }

    // MARK: Body

    var body: some View {
        NavigationStack {
            Group {
                if measurements.isEmpty {
                    FirstRunView()
                } else if let latest {
                    receipt(latest)
                } else {
                    nothingForYou
                }
            }
            .background(Color.ground)
            .toolbarVisibility(.hidden, for: .navigationBar)
            .navigationDestination(for: ScaleMeasurement.self) { m in
                BodyView(measurement: m)
            }
            .navigationDestination(isPresented: $openBody) {
                if let comp = latestComposition { BodyView(measurement: comp) }
            }
            .sheet(item: $whoFor) { m in
                WhoSheet(measurement: m)
            }
            .sheet(isPresented: showRecognitionHelp) {
                RecognitionHelpSheet(
                    slot: recognitionHelpSlot,
                    name: recognitionHelpSlot == myUserSlot
                        ? nil
                        : UserProfiles.displayName(slot: recognitionHelpSlot, json: userNamesJSON))
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: footHaptic)
        .sensoryFeedback(.selection, trigger: lockHaptic)
        .sensoryFeedback(.success, trigger: successHaptic)
        .onAppear {
            celebrateIfNew()
            #if DEBUG
            if DemoData.has("-body") { openBody = true }
            #endif
        }
        .onChange(of: latest?.key) { celebrateIfNew() }
        .onChange(of: unassigned?.key, initial: true) { _, key in
            // Ask once per unrecognised weigh-in; the inline row asks again.
            if let key, key != whoAskedKey, let m = unassigned {
                whoAskedKey = key
                whoFor = m
            }
        }
    }

    /// The trend over the last two weeks; day-to-day change only until there
    /// is enough history for one.
    private func trendSentence(_ m: ScaleMeasurement) -> String? {
        let recent = TrendSentence.weightPoints(mine, since: m.date.addingTimeInterval(-30 * 86400))
        return TrendSentence.lately(.weight, recent) ?? previous.map { Say.change(from: $0, to: m) }
    }

    // MARK: The receipt

    private func receipt(_ m: ScaleMeasurement) -> some View {
        GeometryReader { geo in
            let compact = geo.size.height < 640
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    feet
                        .frame(height: compact ? 120 : 196)
                        .padding(.leading, compact ? 104 : 86)
                        .padding(.top, compact ? Space.s : Space.xl)
                        .padding(.bottom, compact ? Space.m : Space.l)
                    heroRow(m)
                    if let sentence = trendSentence(m) {
                        HStack(alignment: .center, spacing: Space.m) {
                            Text(sentence).font(.say)
                            Spacer(minLength: 0)
                            let line = TrendSentence.weightPoints(mine, since: m.date.addingTimeInterval(-90 * 86400))
                            if line.count > 2 { Sparkline(points: line) }
                        }
                        .padding(.top, Space.m)
                        .opacity(beat == .settled || isLocked ? 1 : 0)
                    }
                    if let usual = doubtful(m) {
                        doubtRow(m, usual: usual).padding(.top, Space.l)
                    }
                    problems(m)
                    if let comp = latestComposition, let c = Composition(comp) {
                        compositionLink(comp, c, latest: m)
                            .padding(.top, Space.xl + 4)
                            .opacity(beat == .settled || isLocked ? 1 : 0)
                    }
                    if let u = unassigned {
                        unassignedRow(u).padding(.top, Space.xl)
                    }
                    if !compact {
                        household.padding(.top, Space.xl)
                    }
                }
                .padding(.horizontal, Space.margin)
                .padding(.bottom, Space.xl)
                // Short content rests on the tab bar; the room goes above the feet.
                .frame(minHeight: geo.size.height, alignment: .bottom)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var isLocked: Bool { beat == .locked }

    @ViewBuilder private var feet: some View {
        switch beat {
        case .pressing(let left, let right):
            FeetPair(leftFilled: left, rightFilled: right, rightPressing: !right)
        default:
            // Listening: while the scale is talking, the feet wait as dots.
            FeetPair(dotted: scaleManager.status.isBusy)
        }
    }

    /// The weight, and how long ago it was on its baseline to the right; under
    /// the weight when a long number leaves no room beside it.
    private func heroRow(_ m: ScaleMeasurement) -> some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let ago = Text(Say.ago(m.date, relativeTo: context.date))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.ink2)
                .lineLimit(1)
                .opacity(beat == .settled || isLocked ? 1 : 0)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .lastTextBaseline, spacing: 0) {
                    hero(m)
                    Spacer(minLength: Space.m)
                    ago
                }
                VStack(alignment: .leading, spacing: Space.xs) {
                    hero(m)
                    ago
                }
            }
        }
    }

    /// The hero's tight tracking, left off the last character: SwiftUI also
    /// takes it from after the last glyph, which clips that glyph's right edge.
    private func heroDigits(_ string: String) -> Text {
        var text = AttributedString(string)
        if let last = text.characters.indices.last {
            text[text.startIndex..<last].tracking = -4
        }
        return Text(text)
    }

    private func hero(_ m: ScaleMeasurement) -> some View {
        let parts = Say.weightParts(m.weightKg)
        return HStack(alignment: .lastTextBaseline, spacing: 4) {
            switch beat {
            case .hunting(let digits):
                SevenSegment(text: digits, height: 84)
                    .padding(.bottom, 4)
            case .pressing:
                heroDigits("––,–").font(.hero).foregroundStyle(.ink3)
            default:
                heroDigits(parts.number)
                    .font(.hero)
                    .contentTransition(.numericText())
            }
            Text(parts.unit)
                .font(.system(size: 28, weight: .bold, design: .rounded))
                .foregroundStyle(.ink2)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .frame(height: 94, alignment: .bottomLeading)
        // Tapping the number is how a reading is moved or deleted.
        .contentShape(.rect)
        .onTapGesture { whoFor = m }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Units.weightString(m.weightKg))
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Move this reading to someone else, or delete it")
    }

    /// Silent when Bluetooth is on and the reading is in Apple Health. A fresh
    /// reading gets a moment to arrive before anything is said about it.
    @ViewBuilder private func problems(_ m: ScaleMeasurement) -> some View {
        if scaleManager.status == .bluetoothOff {
            Text("Bluetooth is off: new weigh-ins wait on the scale.")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.ink2)
                .padding(.top, Space.s)
        }
        if !health.authorized {
            Text("Not in Apple Health: allow it in Household.")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.ink2)
                .padding(.top, Space.s)
        } else if !m.healthSynced && m.date < Date.now.addingTimeInterval(-120) {
            Text("This reading hasn't reached Apple Health yet.")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.ink2)
                .padding(.top, Space.s)
        }
    }

    private func compositionLink(_ comp: ScaleMeasurement, _ c: Composition, latest: ScaleMeasurement) -> some View {
        NavigationLink(value: comp) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(comp.key == latest.key
                         ? "Body composition"
                         : "Composition from \(Say.dayReference(comp.date, relativeTo: .now)), \(comp.date.formatted(date: .omitted, time: .shortened))")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.ink2)
                    Spacer()
                    HStack(spacing: 2) {
                        Text("Body")
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.ink)
                }
                CompositionBar(composition: c)
                CompositionLegend(composition: c)
                    .foregroundStyle(.ink)
            }
            .contentShape(.rect)
        }
        .buttonStyle(PressStyle())
    }

    private func doubtRow(_ m: ScaleMeasurement, usual: Double) -> some View {
        Button {
            whoFor = m
        } label: {
            HStack(spacing: Space.m) {
                FeetGlyph(dotted: true).frame(width: 30)
                Text("That's a long way from your usual \(Units.weightString(usual)). Was it someone else?")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.ink)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.ink3)
            }
            .padding(.vertical, Space.m)
            .overlay(alignment: .top) { Hairline() }
            .overlay(alignment: .bottom) { Hairline() }
        }
        .buttonStyle(PressStyle())
    }

    private func unassignedRow(_ u: ScaleMeasurement) -> some View {
        Button {
            whoFor = u
        } label: {
            HStack(spacing: Space.m) {
                FeetGlyph(dotted: true).frame(width: 30)
                Text("Someone weighed \(Units.weightString(u.weightKg)) \(Say.dayReference(u.date, relativeTo: .now)). Who was that?")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.ink)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.ink3)
            }
            .padding(.vertical, Space.m)
            .overlay(alignment: .top) { Hairline() }
            .overlay(alignment: .bottom) { Hairline() }
        }
        .buttonStyle(PressStyle())
    }

    @ViewBuilder private var household: some View {
        let others = othersToday
        if !others.isEmpty {
            VStack(alignment: .leading, spacing: Space.s) {
                ForEach(others) { m in
                    let name = UserProfiles.displayName(slot: m.userId, json: userNamesJSON)
                    let time = m.date.formatted(date: .omitted, time: .shortened)
                    HStack(alignment: .top, spacing: 10) {
                        FeetGlyph(dotted: Household.isGuest(m.userId)).frame(width: 26)
                        Text(showEveryone
                             ? "\(name) stepped on at \(time): \(Units.weightString(m.weightKg))."
                             : "\(name) stepped on at \(time). Numbers stay on \(name)'s phone.")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.ink2)
                    }
                }
            }
        }
    }

    private var nothingForYou: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            FeetPair(dotted: true).frame(height: 160).padding(.leading, 86)
            Text("Nothing for \(UserProfiles.displayName(slot: myUserSlot, json: userNamesJSON)) yet.")
                .font(.screenTitle)
                .padding(.top, Space.xl)
            Text("\(measurements.count) reading\(measurements.count == 1 ? "" : "s") are stored, none of them yours. Stay on the scale until it shows your P-number, or pick who this phone belongs to in Household.")
                .font(.body)
                .foregroundStyle(.ink2)
            Spacer()
        }
        .padding(.horizontal, Space.margin)
        .padding(.top, Space.xl)
    }

    // MARK: Footprints

    private func celebrateIfNew() {
        guard let m = latest, m.key != celebratedKey else { return }
        celebratedKey = m.key
        // Only fresh readings get the moment; opening the app on an old one doesn't.
        guard m.date > Date.now.addingTimeInterval(-30 * 60) else { return }
        Task { await footprints(final: Say.weightParts(m.weightKg).number) }
    }

    private func footprints(final: String) async {
        if reduceMotion {
            beat = .settled
            withAnimation(.easeInOut(duration: 0.2)) { beat = .locked }
            successHaptic += 1
            try? await Task.sleep(for: .milliseconds(200))
            beat = .settled
            return
        }
        var slow = 1
        #if DEBUG
        if DemoData.has("-footprints") { slow = 10 }
        #endif
        func wait(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms * slow)) }
        beat = .pressing(left: false, right: false)
        await wait(80)
        withAnimation(.smooth(duration: 0.26)) { beat = .pressing(left: true, right: false) }
        footHaptic += 1
        await wait(80)
        withAnimation(.smooth(duration: 0.26)) { beat = .pressing(left: true, right: true) }
        footHaptic += 1
        await wait(40)
        for digits in Self.hunt(toward: final) {
            beat = .hunting(digits)
            await wait(150)
        }
        withAnimation(.snappy) { beat = .locked }
        lockHaptic += 1
        await wait(50)
        successHaptic += 1
        await wait(260)
        beat = .settled
    }

    /// Three near misses before the real number, like the scale's display.
    static func hunt(toward final: String) -> [String] {
        let value = Double(final.replacingOccurrences(of: ",", with: ".")) ?? 0
        let separator = final.contains(",") ? "," : "."
        return [-0.6, 0.5, -0.2].map {
            String(format: "%.1f", value + $0).replacingOccurrences(of: ".", with: separator)
        }
    }
}
