import SwiftUI

/// Formats a driver's pasted work instructions with their ChatGPT plan,
/// under the dispatch rules: one move per paragraph (each becomes a step on
/// the Tasks page), with a start time first.
@MainActor
enum WorkFormatter {
    /// ChatGPT's formatting of `instructions`.
    static func format(_ instructions: String, api: APIClient?) async throws -> String {
        var formatted = ""
        let input = await context(api: api) + "\n\nWORK INSTRUCTIONS:\n" + instructions
        try await ChatGPTLink.shared.respond(instructions: rules, input: input) { formatted += $0 }
        let result = formatted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { throw ChatGPTError.message("ChatGPT sent back nothing. Try again.") }
        return result
    }

    /// What the formatting needs to know beyond the paste: when it is now, where the
    /// driver starts, the company's places (to spell and place stops) and the
    /// crossings as they are right now.
    private static func context(api: APIClient?) async -> String {
        guard let api else { return "" }
        async let startRequest: TodayStart? = try? await api.get("/api/day-start") as TodayStart
        async let placesRequest: LocationList? = try? await api.get("/api/locations", query: ["limit": "200", "lite": "1"]) as LocationList
        async let crossingsRequest: BridgeCrossingLaneList? = try? await api.get("/api/bridge-crossings") as BridgeCrossingLaneList
        let (start, places, crossings) = await (startRequest, placesRequest, crossingsRequest)

        let now = Date().formatted(.dateTime.weekday(.wide).month(.wide).day().year().hour().minute().timeZone())
        var lines = ["NOW: \(now)"]
        if let start = start?.start {
            lines.append("DRIVER STARTS TODAY AT: \(start.locationName)")
        }
        if let items = places?.items, !items.isEmpty {
            lines.append("\nKNOWN LOCATIONS (name — type — address):")
            lines += items.map { place in
                [place.name, place.type?.replacingOccurrences(of: "_", with: " ").capitalized, place.addressLine]
                    .compactMap { $0 }
                    .filter { !$0.isEmpty }
                    .joined(separator: " — ")
            }
        }
        if let lanes = crossings?.lanes, !lanes.isEmpty {
            lines.append("\nCROSSINGS RIGHT NOW (travel time vs usual):")
            lines += lanes.map { lane in
                let usual = lane.typicalTimeMinutes.map { ", usually \($0) min" } ?? ""
                let state = lane.isClosed ? "CLOSED" : "\(lane.travelTimeMinutes) min\(usual)"
                return "\(lane.crossingName) \(lane.direction == .towardNY ? "toward NY" : "toward NJ"): \(state)"
            }
        }
        return lines.joined(separator: "\n")
    }

    private static let rules = """
    You are a drayage dispatch assistant for a container truck driver in the New York / New Jersey port area. \
    The driver pastes the work assigned to them. Rewrite it as clean work instructions, with the best time to \
    start for the quickest work day.

    Rules:
    - Maintain chronological order. Keep the work in the assigned sequence unless instructed otherwise.
    - Use trucking terminology and abbreviations, such as PU, CTNR, BK#, BL#, Appt# and Bobtail.
    - Preserve all operational information. Never omit container numbers, pickup numbers, booking numbers, appointments or chassis requirements.
    - Correct spelling, grammar and punctuation, including terminal and location names.
    - Separate each move into its own instruction for easy reading.
    - Clearly distinguish empty and loaded containers.
    - Preserve special instructions, including conditional drops and equipment handling.
    - Respect appointment times and logistical dependencies.
    - Keep instructions concise and professional, without unnecessary explanations.
    - Do not invent or modify work assignments.

    Use the KNOWN LOCATIONS to correct names; keep any stop not listed as written. \
    Use NOW, the driver's start location and the CROSSINGS only to work out the start time.

    Reply in plain text, no Markdown, no headings, laid out exactly like this, with one blank line between paragraphs:

    START: <best time to start, marked est.> — <one short reason>

    1. <first move, on one line>

    2. <next move, on one line>

    CHECK: <only if something needed is missing or unclear, such as no appointment time; otherwise leave this out>
    """
}

/// The ChatGPT card on the More page: connect, pick the model, disconnect.
struct ChatGPTCard: View {
    @ObservedObject private var chatGPT = ChatGPTLink.shared
    @State private var errorMessage: String?
    @State private var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 14) {
                if let account = chatGPT.account {
                    HStack(spacing: 12) {
                        Image(systemName: "sparkles")
                            .font(.title3.weight(.semibold))
                            .foregroundColor(Brand.linkBlue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("ChatGPT")
                                .font(.headline)
                                .foregroundColor(Brand.navy)
                            Text(account.email)
                                .font(.footnote)
                                .foregroundColor(Brand.muted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 0)
                    }

                    if account.canUsePlan {
                        if !chatGPT.models.isEmpty {
                            HStack {
                                Text("Model")
                                    .foregroundColor(Brand.navy)
                                Spacer()
                                Picker("Model", selection: Binding(
                                    get: { chatGPT.modelSlug ?? "" },
                                    set: { chatGPT.modelSlug = $0 }
                                )) {
                                    ForEach(chatGPT.models) { Text($0.title).tag($0.slug) }
                                }
                                .pickerStyle(.menu)
                            }
                        }
                        Text("Work instructions you add on the Tasks page are formatted automatically.")
                            .font(.subheadline)
                            .foregroundColor(Brand.ink)
                    } else {
                        Text(account.accessToken == nil
                             ? "Your ChatGPT sign-in ended. Sign in again to keep using it."
                             : "Plan usage wasn't allowed. Yard Link needs it to use your ChatGPT plan.")
                            .font(.subheadline)
                            .foregroundColor(Brand.ink)
                        Button(account.accessToken == nil ? "Sign In Again" : "Allow Plan Usage") {
                            Task { await signIn(reconsent: account.accessToken != nil) }
                        }
                        .buttonStyle(DarkButtonStyle())
                        .disabled(chatGPT.signingIn)
                    }

                    Button("Disconnect ChatGPT") {
                        Task {
                            note = await chatGPT.disconnect()
                                ? nil
                                : "Signed out here. OpenAI didn't confirm it, so also remove Yard Link in ChatGPT's settings."
                        }
                    }
                    .buttonStyle(DangerTextButtonStyle())
                } else {
                    Text("Use your ChatGPT Plus or Pro plan to format work instructions automatically when you add them. Your sign-in stays on this phone.")
                        .font(.subheadline)
                        .foregroundColor(Brand.ink)
                    Button {
                        Task { await signIn(reconsent: false) }
                    } label: {
                        if chatGPT.signingIn {
                            ProgressView().tint(.white)
                        } else {
                            Text("Continue with ChatGPT")
                        }
                    }
                    .buttonStyle(DarkButtonStyle())
                    .disabled(chatGPT.signingIn)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardSurface()

            if let errorMessage {
                Text(errorMessage).font(.footnote).foregroundColor(Brand.danger)
            } else if let note {
                Text(note).font(.footnote).foregroundColor(Brand.muted)
            }
        }
        .task {
            if chatGPT.account?.canUsePlan == true && chatGPT.models.isEmpty { await chatGPT.loadModels() }
        }
    }

    private func signIn(reconsent: Bool) async {
        errorMessage = nil
        note = nil
        do {
            try await chatGPT.signIn(reconsent: reconsent)
        } catch ChatGPTError.cancelled {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
