import SwiftUI

/// Plan My Work: the driver pastes the day's work as the dispatcher sent it,
/// and their ChatGPT plan returns it as a clean dispatch sheet with a start
/// time and a plan for the day. The last paste and plan stay on the phone so
/// the sheet can be reopened through the day.
struct WorkPlanView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var chatGPT = ChatGPTLink.shared
    @AppStorage("workPlan.input") private var instructions = ""
    @AppStorage("workPlan.output") private var plan = ""
    @State private var working = false
    @State private var errorMessage: String?
    @State private var limitReached = false
    @State private var copied = false
    @FocusState private var editing: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SectionTitle(text: "Work Instructions")
                VStack(alignment: .leading, spacing: 10) {
                    ZStack(alignment: .topLeading) {
                        if instructions.isEmpty {
                            Text("Paste the work as your dispatcher sent it.")
                                .foregroundColor(Brand.muted)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 8)
                        }
                        TextEditor(text: $instructions)
                            .focused($editing)
                            .frame(minHeight: 150)
                            .scrollContentBackground(.hidden)
                    }
                    HStack(spacing: 10) {
                        Button {
                            if let text = UIPasteboard.general.string { instructions = text }
                        } label: {
                            Label("Paste", systemImage: "doc.on.clipboard")
                        }
                        .buttonStyle(SecondaryButtonStyle())
                        if !instructions.isEmpty {
                            Button {
                                instructions = ""
                                plan = ""
                            } label: {
                                Label("Clear", systemImage: "xmark")
                            }
                            .buttonStyle(SecondaryButtonStyle())
                        }
                    }
                }
                .padding(16)
                .cardSurface()

                Button {
                    editing = false
                    Task { await makePlan() }
                } label: {
                    if working {
                        HStack(spacing: 10) { ProgressView().tint(.white); Text("Planning…") }
                    } else {
                        Label("Plan My Day", systemImage: "sparkles")
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(working || instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if let errorMessage {
                    VStack(alignment: .leading, spacing: 10) {
                        ErrorBanner(message: errorMessage)
                        if limitReached {
                            Link(destination: ChatGPTLink.manageUsageURL) {
                                Label("Manage Usage", systemImage: "arrow.up.right.square")
                            }
                            .buttonStyle(SecondaryButtonStyle())
                        }
                    }
                }

                if !plan.isEmpty {
                    SectionTitle(text: "Dispatch Plan")
                    VStack(alignment: .leading, spacing: 14) {
                        Text(plan)
                            .font(.body)
                            .foregroundColor(Brand.ink)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if !working {
                            HStack(spacing: 10) {
                                Button {
                                    UIPasteboard.general.string = plan
                                    copied = true
                                    Task {
                                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                                        copied = false
                                    }
                                } label: {
                                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                                }
                                .buttonStyle(SecondaryButtonStyle())
                                ShareLink(item: plan) {
                                    Label("Share", systemImage: "square.and.arrow.up")
                                }
                                .buttonStyle(SecondaryButtonStyle())
                            }
                        }
                    }
                    .padding(16)
                    .cardSurface()
                }
            }
            .padding(16)
            .padding(.bottom, 40)
        }
        .scrollDismissesKeyboard(.interactively)
        .screenBackground()
        .navigationTitle("Plan My Work")
        .navigationBarTitleDisplayMode(.inline)
        .lightBar()
    }

    private func makePlan() async {
        working = true
        errorMessage = nil
        limitReached = false
        plan = ""
        defer { working = false }
        let input = await context() + "\n\nWORK INSTRUCTIONS:\n" + instructions
        do {
            try await chatGPT.respond(instructions: Self.rules, input: input) { text in
                Task { @MainActor in plan += text }
            }
        } catch let error as ChatGPTError {
            if error == .cancelled { return }
            limitReached = error == .usageLimit
            errorMessage = error.localizedDescription
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// What the plan needs to know beyond the paste: when it is now, where the
    /// driver starts, the company's places (to spell and place stops) and the
    /// crossings as they are right now.
    private func context() async -> String {
        guard let api = model.api else { return "" }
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
    The driver pastes the work assigned to them. Rewrite it as a clean dispatch sheet, then plan the day for the \
    quickest work day.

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

    Use the KNOWN LOCATIONS to correct names and to judge distances; keep any stop not listed as written. \
    Use the driver's start location, NOW and the CROSSINGS for timing. Times you work out are estimates: mark them "est." \
    If something needed is missing or unclear (no appointment time, an unknown stop), list it under QUESTIONS — never guess it.

    Reply in plain text, no Markdown, in exactly this layout:

    START TIME: <time> — <one short reason>

    MOVES
    1. <move>
    2. <move>

    DAY PLAN
    - <leave-by time and route or crossing for each move, in the assigned order>
    - <only if the instructions allow a different order: a faster order, labeled SUGGESTION>

    QUESTIONS
    - <only if any; otherwise leave this section out>
    """
}

/// The ChatGPT card on the More page: connect, pick the model, open Plan My Work, disconnect.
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
                        NavigationLink {
                            WorkPlanView()
                        } label: {
                            Label("Plan My Work", systemImage: "list.bullet.clipboard")
                        }
                        .buttonStyle(PrimaryButtonStyle())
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
                    Text("Use your ChatGPT Plus or Pro plan to clean up work instructions and plan your day. Your sign-in stays on this phone.")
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
