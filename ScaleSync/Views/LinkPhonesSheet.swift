//
//  LinkPhonesSheet.swift
//  ScaleSync
//
//  Household › Other phones. One phone shows the household code, the other
//  types it in; from then on they pass each other's readings on (PeerSync).
//

import SwiftUI

struct LinkPhonesSheet: View {
    @EnvironmentObject var peers: PeerSync
    @Environment(\.dismiss) private var dismiss

    @State private var typed = ""
    @State private var problem: String?
    @State private var confirmLeave = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("The scale talks to whichever phone answers first, so a weigh-in sometimes lands on the wrong one. Linked phones pass each other's readings on over Bluetooth whenever they are near each other. No server, no account.")
                        .font(.body)

                    if let code = peers.code {
                        SectionLabel("This household's code")
                        Hairline()
                        Text(PeerSync.display(code))
                            .font(.system(.title, design: .monospaced, weight: .bold))
                            .textSelection(.enabled)
                            .padding(.vertical, Space.l)
                            .accessibilityLabel(code.map { String($0) }.joined(separator: " "))
                        Text("Type it on the other phone, in Household › Other phones. Keep both apps open until the first exchange is through; after that it happens by itself.")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.ink2)
                        Text(status)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.ink)
                            .padding(.top, Space.m)
                        Button(peers.activity == .idle ? "Exchange now" : "Exchanging…") { peers.exchangeNow() }
                            .buttonStyle(CrayonButtonStyle())
                            .disabled(peers.activity != .idle)
                            .padding(.top, Space.m)
                    } else {
                        Button("Start a household on this phone") { peers.createHousehold() }
                            .buttonStyle(CrayonButtonStyle())
                            .padding(.top, Space.xl)
                    }

                    SectionLabel(peers.isLinked ? "Join a different household" : "Or join one")
                    Hairline()
                    HStack(spacing: Space.m) {
                        TextField("Code from the other phone", text: $typed)
                            .font(.system(.body, design: .monospaced, weight: .semibold))
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .submitLabel(.join)
                            .onSubmit(join)
                        Button("Join", action: join)
                            .font(.system(.body, design: .rounded, weight: .semibold))
                            .foregroundStyle(.crayon)
                            .disabled(typed.isEmpty)
                    }
                    .frame(minHeight: 56)
                    Hairline()
                    if let problem {
                        Text(problem)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.ink2)
                            .padding(.top, Space.s)
                    }

                    Text("Readings travel sealed with the code; whoever has it can read this household's readings while nearby. Every phone still writes only its own person to Apple Health, and whether you see the others' numbers stays the switch in Household. Guests stay on the phone that added them.")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.ink2)
                        .padding(.top, Space.xl)

                    if peers.isLinked {
                        Button("Stop passing readings on") { confirmLeave = true }
                            .font(.system(.body, design: .rounded, weight: .semibold))
                            .foregroundStyle(.ink)
                            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
                            .overlay(alignment: .top) { Hairline() }
                            .overlay(alignment: .bottom) { Hairline() }
                            .padding(.top, Space.xl)
                    }
                }
                .padding(.horizontal, Space.margin)
                .padding(.vertical, Space.l)
            }
            .background(Color.raised)
            .navigationTitle("Other phones")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .confirmationDialog("Stop passing readings on?", isPresented: $confirmLeave, titleVisibility: .visible) {
                Button("Stop", role: .destructive) { peers.leave() }
            } message: {
                Text("Readings already on this phone stay. The other phones keep the code.")
            }
        }
    }

    /// Whether the phones have actually talked, in so many words.
    private var status: String {
        switch peers.activity {
        case .looking: return "Looking for the other phone…"
        case .exchanging: return "Exchanging readings…"
        case .idle: break
        }
        if let problem = peers.problem { return problem }
        guard let date = peers.lastExchange else { return "The phones haven't exchanged anything yet." }
        return "Last exchanged \(date.formatted(date: .abbreviated, time: .shortened))."
    }

    private func join() {
        if peers.join(typed) {
            typed = ""
            problem = nil
        } else {
            problem = "That isn't a whole code yet: 12 letters and digits."
        }
    }
}
