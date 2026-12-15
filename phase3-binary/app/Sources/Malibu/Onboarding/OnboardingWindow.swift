import AppKit
import SwiftUI

// Onboarding is a plain NSWindow hosting a SwiftUI view so we can open it
// without a Scene, from an LSUIElement app that otherwise has no windows.

@MainActor
enum OnboardingWindow {
    static func make(
        agent: MalibuAgent,
        replacementConfirmed: Bool = false,
        repairExistingInstall: Bool = false,
        onDone: @escaping () -> Void
    ) -> NSWindow {
        let root = OnboardingRootView(
            agent: agent,
            replacementConfirmed: replacementConfirmed,
            repairExistingInstall: repairExistingInstall,
            onDone: onDone
        )
        let hosting = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .closable]
        window.title = "Set up Malibu"
        window.setContentSize(NSSize(width: 560, height: 760))
        window.center()
        window.isReleasedWhenClosed = false
        return window
    }
}

enum OnboardingCopy {
    static let idleDetail = "Installs provider software, picks a model, and registers this Mac for customer work."
    static let repairDetail = "Repairs the background service while preserving your provider identity and downloaded model files."
    static let installingFallback = "Installing provider software. This screen shows each step as it starts."
    static let importingProviderAccess = "Confirming saved provider access before Malibu attaches."
    static let liveDetailPrefix = "Using"
    static let testingModelTitle = "Testing the model"

    static func testingModelDetail(_ model: String) -> String {
        "Sending one test request to \(model) on this Mac."
    }

    static func selfTestFailed(model: String, reason: String) -> String {
        "The provider started, but a test request to \(model) did not complete. \(reason)"
    }

    static let selfTestSkippedOutdated = "This provider software is too old for a local test request, so Malibu marked it live without one."
    static let selfTestOpenAnyway = "Open Malibu"
    static let installedOnBatteryTitle = "Installed · paused on battery"
    static func installedOnBatteryDetail(_ model: String) -> String {
        "\(model) is installed on this Mac. It takes no customer work on battery; plug in and Malibu shows when it starts serving."
    }

    static func loginItemNotAdded(_ reason: String) -> String {
        "Malibu could not add itself to Login Items, so it will not reopen after a restart: \(reason)"
    }

    /// The Earn path's starting point (#2801 step 6): the Mac's memory and the
    /// rule the installer uses, before any model is known.
    static func earnStartingModelLine(ramGB: Int) -> String {
        "This Mac has \(ramGB) GB of memory. Malibu starts serving a paid model that fits and checks larger ones later in the background."
    }

    /// The starting model with its RAM fit from the signed catalog, when the
    /// catalog has its row, and the download size the installer printed for
    /// it (#2801 step 6).
    static func startingModelLine(
        model: String,
        rows: [MalibuModelRow],
        ramGB: Int,
        downloadBytes: Double?
    ) -> String {
        let row = rows.first { $0.id == model || $0.displayID == model || $0.warmLoadModelID == model }
        var parts = ["\(liveDetailPrefix) \(model)"]
        if row?.fit == "fits" {
            parts.append("Fits this Mac (\(ramGB) GB)")
        }
        if let downloadBytes, downloadBytes > 0 {
            let gigabytes = (downloadBytes / 1_073_741_824).formatted(.number.precision(.fractionLength(1)))
            parts.append("\(gigabytes) GB download")
        }
        return parts.joined(separator: " · ") + "."
    }
    static let referralCaption = "Paste the code or malibu.tech/j#... link from the person who invited you. Malibu sends it once during setup and does not store the invite."
    static let referralChecking = "Checking provider software..."
    static let earnTitle = "Earn with this Mac"
    static let earnDetail = "Paste your invite and launch. Malibu installs the provider, picks the model that fits this Mac, and starts serving. You can still chat locally."
    static let walletLater = "No wallet needed to start. Add one any time later."
    static let localTitle = "Run AI on this Mac only"
    static let localDetail = "No invite or account needed. Private, on Apple Silicon, with an OpenAI and Anthropic compatible local API."

    /// Fit, and download size when the signed catalog reports it (#2801).
    static func localModelFitLine(_ model: LocalStarterModel, ramGB: Int, rows: [MalibuModelRow]) -> String {
        let fit = model.fit(forRAMGB: ramGB)
        guard fit != .wontFit else { return "Needs \(model.minRAMGB) GB memory" }
        let row = rows.first { $0.id == model.id || $0.displayID == model.id }
        guard let bytes = row?.downloadTransaction?.estimatedBytes, bytes > 0 else { return fit.label }
        let gb = (Double(bytes) / 1_073_741_824).formatted(.number.precision(.fractionLength(1)))
        return "\(fit.label) · \(gb) GB download"
    }

    static func wontFitHelp(ramGB: Int) -> String {
        "This Mac has \(ramGB) GB of memory, too little for this model."
    }

    static func canStartLocal(modelID: String, ramGB: Int) -> Bool {
        guard let model = LocalStarterModel.catalog.first(where: { $0.id == modelID }) else { return false }
        return model.fit(forRAMGB: ramGB) != .wontFit
    }

    static let referralUnavailable = "Invite entry is unavailable with the currently installed provider software. Update Malibu and provider software, then check again."

    static func advancedFailureDiagnostics(
        message: String,
        installLogLines: [String],
        providerLogLines: [String]
    ) -> [String] {
        var details = [LogTailBuffer.redacted(message)]
        details.append(contentsOf: installLogLines.map(LogTailBuffer.redacted))
        details.append(contentsOf: providerLogLines.map(LogTailBuffer.redacted))
        return details.filter { !$0.isEmpty }
    }
}

private struct OnboardingRootView: View {
    @ObservedObject var agent: MalibuAgent
    let repairExistingInstall: Bool
    let onDone: () -> Void
    @StateObject private var controller: LaunchProviderController
    @State private var selectedLocalModelID: String = LocalStarterModel.recommended().id
    @ObservedObject private var models = ModelManagementStore.shared

    init(
        agent: MalibuAgent,
        replacementConfirmed: Bool,
        repairExistingInstall: Bool,
        onDone: @escaping () -> Void
    ) {
        self.agent = agent
        self.repairExistingInstall = repairExistingInstall
        self.onDone = onDone
        _controller = StateObject(
            wrappedValue: LaunchProviderController(
                agent: agent,
                replacementConfirmed: replacementConfirmed,
                repairExistingInstall: repairExistingInstall
            )
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                MalibuBrandTile()
                    .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Malibu")
                        .font(.system(size: 13, weight: .medium))
                        .tracking(0.5)
                        .foregroundStyle(.secondary)
                    Text("Private local Chat on your Mac. Earn by sharing spare capacity.")
                        .font(.system(size: 28, weight: .semibold))
                }
            }
            Divider()

            ScrollView {
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .padding(28)
        .frame(minWidth: 460, minHeight: 560)
        // Download sizes for the local picker come from the signed catalog.
        .task {
            await models.refresh(
                currentModelID: agent.snapshot.currentModelID,
                peer: MalibuModelPeerEvidence(snapshot: agent.snapshot),
                background: true
            )
        }
        .task {
            if !repairExistingInstall {
                await controller.refreshReferralInputAvailability()
            }
            await controller.refreshFromExistingInstall()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch controller.stage {
        case .idle:
            if !repairExistingInstall {
                // #2801 / #2791: earning and local-only sit side by side; the
                // invite field and Launch button need no disclosure.
                VStack(alignment: .leading, spacing: 14) {
                    setupCard(
                        title: OnboardingCopy.earnTitle,
                        detail: OnboardingCopy.earnDetail
                    ) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(OnboardingCopy.earnStartingModelLine(ramGB: LocalStarterModel.currentMacRAMGB()))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("malibu.onboarding.earn.startingModel")
                            referralAvailability
                            launchButton(title: "Launch Provider")
                                .keyboardShortcut(.defaultAction)
                            Text(OnboardingCopy.walletLater)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("malibu.onboarding.earn")

                    setupCard(
                        title: OnboardingCopy.localTitle,
                        detail: OnboardingCopy.localDetail
                    ) {
                        VStack(alignment: .leading, spacing: 10) {
                            localModelPicker
                            Button("Start Local AI") {
                                Task { await controller.launchLocalOnly(model: selectedLocalModelID) }
                            }
                            .disabled(!OnboardingCopy.canStartLocal(
                                modelID: selectedLocalModelID,
                                ramGB: LocalStarterModel.currentMacRAMGB()
                            ))
                        }
                    }
                    .accessibilityIdentifier("malibu.onboarding.local")
                }
            } else {
                stageRow(
                    title: "Repair ready",
                    detail: OnboardingCopy.repairDetail
                ) {
                    launchButton(title: "Repair Provider")
                }
            }
        case .runningCLIInstall:
            stageRow(
                title: "Installing provider",
                detail: OnboardingCopy.installingFallback
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    installProgressMeter
                    advancedLogDisclosure(lines: controller.installLogLines)
                }
            }
        case .startingAgent:
            stageRow(
                title: "Starting",
                detail: AgentSnapshotPresenter.publicErrorDetail(
                    agent.providerStartFailure ?? agent.snapshot.lastError
                )
                    ?? "Waiting for the background provider to become healthy."
            ) {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView().controlSize(.small)
                    advancedLogDisclosure(lines: agent.logLines)
                }
            }
        case .importingProviderCredential:
            stageRow(
                title: "Confirming provider access",
                detail: OnboardingCopy.importingProviderAccess
            ) {
                ProgressView().controlSize(.small)
            }
        case let .testingModel(model):
            stageRow(
                title: OnboardingCopy.testingModelTitle,
                detail: OnboardingCopy.testingModelDetail(model)
            ) {
                ProgressView().controlSize(.small)
            }
        case let .live(model, _):
            VStack(alignment: .leading, spacing: 16) {
                stageRow(
                    title: "Provider live",
                    detail: OnboardingCopy.startingModelLine(
                        model: model,
                        rows: models.rows,
                        ramGB: LocalStarterModel.currentMacRAMGB(),
                        downloadBytes: controller.startingModelDownloadBytes
                    )
                ) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
                Button("Open Malibu") { onDone() }
                    // The installed CLI's signed catalog gives the fit and size.
                    .task(id: model) {
                        await models.refresh(
                            currentModelID: agent.snapshot.currentModelID,
                            peer: MalibuModelPeerEvidence(snapshot: agent.snapshot),
                            background: true
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MalibuBrand.coral)
                    .keyboardShortcut(.defaultAction)
            }
        case let .pausedOnBattery(model):
            VStack(alignment: .leading, spacing: 16) {
                stageRow(
                    title: OnboardingCopy.installedOnBatteryTitle,
                    detail: OnboardingCopy.installedOnBatteryDetail(model)
                ) {
                    Image(systemName: "battery.50").foregroundStyle(.secondary)
                }
                Button("Open Malibu") { onDone() }
                    .buttonStyle(.borderedProminent)
                    .tint(MalibuBrand.coral)
                    .keyboardShortcut(.defaultAction)
            }
        case let .failed(stage, retryable, message):
            stageRow(
                title: retryable ? "Needs retry" : "Setup failed",
                detail: AgentSnapshotPresenter.publicErrorDetail(message)
                    ?? "Details are available in Diagnostics."
            ) {
                VStack(alignment: .leading, spacing: 8) {
                    if stage == "referral", !repairExistingInstall {
                        referralAvailability
                    }
                    if retryable {
                        launchButton(title: "Retry")
                    }
                    if stage == "selfTest" {
                        // The provider is installed and attached; the Mac
                        // is usable while the model test is retried later.
                        Button(OnboardingCopy.selfTestOpenAnyway) {
                            Task {
                                await controller.continueAfterFailedModelTest()
                                onDone()
                            }
                        }
                    }
                    advancedFailureDisclosure(message: message)
                }
            }
        }
    }

    /// One live progress line (#2801): GB done and total while the model
    /// downloads, the active stage after it.
    @ViewBuilder
    private var installProgressMeter: some View {
        let progress = controller.installProgress ?? .starting
        VStack(alignment: .leading, spacing: 8) {
            ProgressView(value: progress.overallFraction)
                .progressViewStyle(.linear)
            HStack(alignment: .firstTextBaseline) {
                Text(progress.progressLine)
                    .font(.callout)
                    .monospacedDigit()
                    .lineLimit(2)
                    .accessibilityIdentifier("malibu.onboarding.progress")
                Spacer()
                if let started = controller.installStartedAt {
                    Text(formattedElapsed(since: started))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .accessibilityLabel("Elapsed \(formattedElapsed(since: started))")
                }
            }
        }
    }

    private var localModelPicker: some View {
        let ramGB = LocalStarterModel.currentMacRAMGB()
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(LocalStarterModel.catalog) { model in
                let fit = model.fit(forRAMGB: ramGB)
                let fits = fit != .wontFit
                let isSelected = selectedLocalModelID == model.id
                Button {
                    selectedLocalModelID = model.id
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(isSelected ? MalibuBrand.coral : .secondary)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(model.displayName)
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(.primary)
                                if model.uncensored {
                                    Text("Uncensored")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(MalibuBrand.coral)
                                }
                                Spacer()
                                Text(OnboardingCopy.localModelFitLine(model, ramGB: ramGB, rows: models.rows))
                                    .font(.caption2)
                                    .monospacedDigit()
                                    .foregroundStyle(fit == .fits ? .green : (fit == .tight ? .orange : .secondary))
                            }
                            Text(model.summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        isSelected ? MalibuBrand.coral.opacity(0.07) : Color(nsColor: .controlBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 8)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(isSelected ? MalibuBrand.coral.opacity(0.6) : Color.primary.opacity(0.08), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!fits)
                .opacity(fits ? 1 : 0.5)
                .help(fits ? "" : OnboardingCopy.wontFitHelp(ramGB: ramGB))
                .accessibilityHint(fits ? "" : OnboardingCopy.wontFitHelp(ramGB: ramGB))
            }
        }
    }

    @ViewBuilder
    private func setupCard<Content: View>(title: String, detail: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08), lineWidth: 1))
    }

    @ViewBuilder
    private func advancedLogDisclosure(lines: [String]) -> some View {
        if !lines.isEmpty {
            DisclosureGroup("Diagnostics") {
                ScrollView {
                    Text(lines.suffix(20).map(LogTailBuffer.redacted).joined(separator: "\n"))
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 160)
            }
        }
    }

    @ViewBuilder
    private func advancedFailureDisclosure(message: String) -> some View {
        let visibleDetails = OnboardingCopy.advancedFailureDiagnostics(
            message: message,
            installLogLines: controller.installLogLines,
            providerLogLines: agent.logLines
        )
        if !visibleDetails.isEmpty {
            DisclosureGroup("Diagnostics") {
                ScrollView {
                    Text(visibleDetails.suffix(20).joined(separator: "\n"))
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 160)
            }
        }
    }

    @ViewBuilder
    private func stageRow<Content: View>(title: String, detail: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(title).font(.headline)
            }
            Text(detail).font(.callout).foregroundStyle(.secondary)
            content()
        }
    }

    private func metric(title: String, value: String, footnote: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(size: 20, weight: .semibold, design: .rounded))
            if let footnote {
                Text(footnote).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.gray.opacity(0.08)))
    }

    private func launchButton(title: String) -> some View {
        Button {
            Task {
                if case .failed = controller.stage {
                    await controller.retry()
                } else {
                    await controller.launch()
                }
            }
        } label: {
            Text(title)
        }
        .buttonStyle(.borderedProminent)
        .tint(MalibuBrand.coral)
    }

    private var referralField: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Invite code (required for private pre-beta)")
                .font(.callout.weight(.medium))
            TextField("MAL1-S-… or invite link", text: $controller.referralInput)
                .textFieldStyle(.roundedBorder)
                .textContentType(.oneTimeCode)
                .disableAutocorrection(true)
            Text(OnboardingCopy.referralCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var referralAvailability: some View {
        if !controller.referralAvailabilityChecked {
            Text(OnboardingCopy.referralChecking)
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if controller.referralInputAvailable {
            referralField
        } else {
            VStack(alignment: .leading, spacing: 5) {
                Text(OnboardingCopy.referralUnavailable)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Check again") {
                    Task { await controller.refreshReferralInputAvailability() }
                }
                .buttonStyle(.link)
            }
        }
    }

    private func formattedElapsed(since start: Date) -> String {
        let seconds = max(0, Int(Date().timeIntervalSince(start)))
        let minutes = seconds / 60
        let remainder = seconds % 60
        if minutes >= 60 {
            let hours = minutes / 60
            let mins = minutes % 60
            return String(format: "%d:%02d:%02d", hours, mins, remainder)
        }
        return String(format: "%d:%02d", minutes, remainder)
    }
}
