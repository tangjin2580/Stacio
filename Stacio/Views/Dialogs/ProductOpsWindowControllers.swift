import AppKit

public enum FeedbackSubmissionState: Equatable {
    case draft
    case submitting
    case failed
    case succeeded
}

@MainActor
public final class FeedbackWindowController: NSWindowController {
    private let configuration: ProductOpsConfiguration
    private let contextProvider: () -> FeedbackDiagnosticContext
    private let submitter: FeedbackSubmitting
    private let idempotencyStore: FeedbackIdempotencyKeyStoring
    private let diagnosticLogRecorder: FeedbackDiagnosticLogRecording

    private let titleField = NSTextField()
    private let typePopup = NSPopUpButton()
    private let descriptionTextView = NSTextView()
    private let contactField = NSTextField()
    private let diagnosticsLabel = NSTextField(labelWithString: "")
    private let includeDiagnosticsCheckbox = NSButton(
        checkboxWithTitle: L10n.ProductOps.feedbackIncludeDiagnostics,
        target: nil,
        action: nil
    )
    private let previewDiagnosticsButton = NSButton(
        title: L10n.ProductOps.feedbackPreviewDiagnostics,
        target: nil,
        action: nil
    )
    private let statusLabel = NSTextField(labelWithString: "")
    private let copyErrorButton = NSButton(title: L10n.ProductOps.copyError, target: nil, action: nil)
    private let submitButton = NSButton(title: L10n.ProductOps.submitFeedback, target: nil, action: nil)
    private var lastErrorDescription = ""
    private var frozenDiagnosticContext: FeedbackDiagnosticContext?
    public private(set) var submissionState: FeedbackSubmissionState = .draft

    public var shouldReuseAfterClose: Bool {
        submissionState != .succeeded
    }

    public convenience init(
        configuration: ProductOpsConfiguration,
        context: FeedbackDiagnosticContext,
        submitter: FeedbackSubmitting? = nil,
        idempotencyStore: FeedbackIdempotencyKeyStoring = FeedbackIdempotencyKeyStore(),
        diagnosticLogRecorder: FeedbackDiagnosticLogRecording = FeedbackDiagnosticLogStore.shared
    ) {
        self.init(
            configuration: configuration,
            contextProvider: { context },
            submitter: submitter,
            idempotencyStore: idempotencyStore,
            diagnosticLogRecorder: diagnosticLogRecorder
        )
    }

    public init(
        configuration: ProductOpsConfiguration,
        contextProvider: @escaping () -> FeedbackDiagnosticContext,
        submitter: FeedbackSubmitting? = nil,
        idempotencyStore: FeedbackIdempotencyKeyStoring = FeedbackIdempotencyKeyStore(),
        diagnosticLogRecorder: FeedbackDiagnosticLogRecording = FeedbackDiagnosticLogStore.shared
    ) {
        self.configuration = configuration
        self.contextProvider = contextProvider
        self.submitter = submitter ?? FeedbackSubmissionService(configuration: configuration)
        self.idempotencyStore = idempotencyStore
        self.diagnosticLogRecorder = diagnosticLogRecorder
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 620),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.ProductOps.feedbackTitle
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        recordFeedbackEvent(
            level: .info,
            eventCode: .feedbackWindowOpened,
            result: .succeeded
        )
        window.contentView = makeContentView()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func submitPressed(_ sender: Any?) {
        submitCurrentReport(requiresConfirmation: true)
    }

    func submitCurrentReportForTesting() {
        submitCurrentReport(requiresConfirmation: false)
    }

    private func submitCurrentReport(requiresConfirmation: Bool) {
        guard submissionState != .submitting,
              submissionState != .succeeded
        else {
            return
        }
        let report = currentReport()
        let validationErrors = report.validationErrors
        guard validationErrors.isEmpty else {
            renderSubmissionFailure(validationErrors.map(\.displayName).joined(separator: "；"))
            return
        }
        guard requiresConfirmation == false || confirmSubmission() else {
            return
        }
        let submissionContext = contextForSubmission(report: report)
        let idempotencyKey = idempotencyStore.key(for: report, context: submissionContext)
        recordFeedbackEvent(
            level: .info,
            eventCode: .feedbackSubmissionStarted,
            result: .started
        )
        statusLabel.textColor = StacioDesignSystem.theme.secondaryTextColor
        statusLabel.stringValue = L10n.ProductOps.feedbackSubmitting
        submitButton.isEnabled = false
        copyErrorButton.isHidden = true
        submissionState = .submitting

        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await submitter.submit(
                    report: report,
                    context: submissionContext,
                    idempotencyKey: idempotencyKey
                )
                idempotencyStore.clearKey(for: report, context: submissionContext, matching: idempotencyKey)
                submissionState = .succeeded
                statusLabel.textColor = StacioDesignSystem.theme.successColor
                statusLabel.stringValue = L10n.ProductOps.feedbackSubmitted
                recordFeedbackEvent(
                    level: .info,
                    eventCode: .feedbackSubmissionSucceeded,
                    result: .succeeded
                )
            } catch {
                recordFeedbackEvent(
                    level: .error,
                    eventCode: .feedbackSubmissionFailed,
                    result: .failed,
                    errorCategory: feedbackErrorCategory(for: error)
                )
                renderSubmissionFailure(error.localizedDescription)
            }
            if submissionState != .succeeded {
                submitButton.isEnabled = true
            }
        }
    }

    @objc private func copyErrorPressed(_ sender: Any?) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lastErrorDescription, forType: .string)
    }

    @objc private func previewDiagnosticsPressed(_ sender: Any?) {
        guard includeDiagnosticsCheckbox.state == .on else {
            return
        }
        let context = freezeDiagnosticContext()
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.ProductOps.feedbackDiagnosticsPreviewTitle
        alert.informativeText = context.visibleSummary
        alert.addButton(withTitle: L10n.Common.ok)
        alert.runModal()
    }

    func setIncludeDiagnosticsForTesting(_ enabled: Bool) {
        includeDiagnosticsCheckbox.state = enabled ? .on : .off
        includeDiagnosticsChanged(nil)
    }

    func diagnosticsPreviewTextForTesting() -> String {
        freezeDiagnosticContext().visibleSummary
    }

    @objc private func includeDiagnosticsChanged(_ sender: Any?) {
        if includeDiagnosticsCheckbox.state == .on {
            diagnosticsLabel.stringValue = freezeDiagnosticContext().compactVisibleSummary
            previewDiagnosticsButton.isEnabled = true
        } else {
            frozenDiagnosticContext = nil
            var context = contextProvider()
            context.diagnostics.removeValue(forKey: FeedbackDiagnosticTraceStore.diagnosticsKey)
            context.diagnostics.removeValue(forKey: FeedbackDiagnosticLogStore.diagnosticsKey)
            diagnosticsLabel.stringValue = context.compactVisibleSummary
            previewDiagnosticsButton.isEnabled = false
        }
    }

    private func freezeDiagnosticContext() -> FeedbackDiagnosticContext {
        if let frozenDiagnosticContext {
            return frozenDiagnosticContext
        }
        let context = contextProvider()
        frozenDiagnosticContext = context
        return context
    }

    private func contextForSubmission(report: FeedbackReport) -> FeedbackDiagnosticContext {
        report.includeDiagnostics ? freezeDiagnosticContext() : contextProvider()
    }

    func renderSubmissionFailureForTesting(_ message: String) {
        renderSubmissionFailure(message)
    }

    private func renderSubmissionFailure(_ message: String) {
        lastErrorDescription = message
        submissionState = .failed
        statusLabel.textColor = StacioDesignSystem.theme.dangerColor
        statusLabel.stringValue = L10n.ProductOps.feedbackFailedPrefix + message
        copyErrorButton.isHidden = false
        submitButton.isEnabled = true
    }

    private func recordFeedbackEvent(
        level: FeedbackDiagnosticLogLevel,
        eventCode: FeedbackDiagnosticLogEventCode,
        result: FeedbackDiagnosticLogResult,
        errorCategory: FeedbackDiagnosticLogErrorCategory? = nil
    ) {
        diagnosticLogRecorder.record(
            level: level,
            subsystem: .feedback,
            eventCode: eventCode,
            stage: eventCode == .feedbackWindowOpened ? .open : .submit,
            result: result,
            errorCategory: errorCategory,
            resourceIdentities: []
        )
    }

    private func feedbackErrorCategory(for error: Error) -> FeedbackDiagnosticLogErrorCategory {
        switch ProductOpsError.classify(error) {
        case .offline:
            return .network
        case .timeout:
            return .timeout
        case .missingAPIBaseURL, .missingFeedbackProductAPIKey, .invalidURL, .invalidFeedbackReport:
            return .configuration
        case .rateLimited, .server:
            return .unavailable
        case .client, .invalidResponseStatus, .backend:
            return .transport
        case .invalidOfflineLicenseToken, .licenseIdentityMismatch, .invalidSignedLicenseToken,
             .licenseClaimsMismatch, .licenseStorageUnavailable:
            return .authorization
        }
    }

    private func currentReport() -> FeedbackReport {
        FeedbackReport(
            title: titleField.stringValue,
            type: FeedbackType.allCases[safe: typePopup.indexOfSelectedItem] ?? .other,
            description: descriptionTextView.string,
            contact: contactField.stringValue,
            includeDiagnostics: includeDiagnosticsCheckbox.state == .on
        )
    }

    private func confirmSubmission() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.ProductOps.feedbackConfirmTitle
        alert.informativeText = L10n.ProductOps.feedbackConfirmMessage
        alert.addButton(withTitle: L10n.ProductOps.submitFeedback)
        alert.addButton(withTitle: L10n.Common.cancel)
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func makeContentView() -> NSView {
        let root = StacioAppearanceRefreshView()
        root.translatesAutoresizingMaskIntoConstraints = false
        StacioDesignSystem.applyInspectorContentSurface(root)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        stack.addArrangedSubview(header(title: L10n.ProductOps.feedbackTitle, subtitle: L10n.ProductOps.feedbackSubtitle))
        stack.addArrangedSubview(formRow(label: L10n.ProductOps.feedbackTitleField, control: titleField))
        titleField.placeholderString = "例如：连接后状态没有刷新"
        titleField.setAccessibilityIdentifier("Stacio.Feedback.title")
        StacioDesignSystem.styleTextField(titleField)

        typePopup.addItems(withTitles: FeedbackType.allCases.map(\.displayName))
        typePopup.setAccessibilityIdentifier("Stacio.Feedback.type")
        StacioDesignSystem.stylePopupButton(typePopup)
        stack.addArrangedSubview(formRow(label: L10n.ProductOps.feedbackType, control: typePopup))

        let descriptionScroll = NSScrollView()
        descriptionScroll.hasVerticalScroller = true
        descriptionScroll.borderType = .bezelBorder
        descriptionScroll.translatesAutoresizingMaskIntoConstraints = false
        descriptionScroll.setAccessibilityIdentifier("Stacio.Feedback.description")
        descriptionTextView.minSize = NSSize(width: 0, height: 140)
        descriptionTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        descriptionTextView.isVerticallyResizable = true
        descriptionTextView.isHorizontallyResizable = false
        descriptionTextView.autoresizingMask = [.width]
        descriptionTextView.textContainer?.containerSize = NSSize(width: 520, height: CGFloat.greatestFiniteMagnitude)
        descriptionTextView.textContainer?.widthTracksTextView = true
        descriptionTextView.font = .systemFont(ofSize: NSFont.systemFontSize)
        descriptionTextView.textColor = StacioDesignSystem.theme.primaryTextColor
        descriptionScroll.documentView = descriptionTextView
        NSLayoutConstraint.activate([
            descriptionScroll.widthAnchor.constraint(equalToConstant: 520),
            descriptionScroll.heightAnchor.constraint(equalToConstant: 150)
        ])
        stack.addArrangedSubview(labeledBlock(label: L10n.ProductOps.feedbackDescription, control: descriptionScroll))

        contactField.placeholderString = "邮箱，选填"
        contactField.setAccessibilityIdentifier("Stacio.Feedback.contact")
        StacioDesignSystem.styleTextField(contactField)
        stack.addArrangedSubview(formRow(label: L10n.ProductOps.feedbackContact, control: contactField))

        includeDiagnosticsCheckbox.state = .on
        diagnosticsLabel.stringValue = freezeDiagnosticContext().compactVisibleSummary
        diagnosticsLabel.setAccessibilityIdentifier("Stacio.Feedback.diagnostics")
        diagnosticsLabel.textColor = StacioDesignSystem.theme.secondaryTextColor
        diagnosticsLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        diagnosticsLabel.maximumNumberOfLines = 0
        includeDiagnosticsCheckbox.setAccessibilityIdentifier("Stacio.Feedback.includeDiagnostics")
        includeDiagnosticsCheckbox.font = .systemFont(ofSize: NSFont.systemFontSize)
        includeDiagnosticsCheckbox.target = self
        includeDiagnosticsCheckbox.action = #selector(includeDiagnosticsChanged(_:))
        previewDiagnosticsButton.isEnabled = true
        previewDiagnosticsButton.target = self
        previewDiagnosticsButton.action = #selector(previewDiagnosticsPressed(_:))
        previewDiagnosticsButton.setAccessibilityIdentifier("Stacio.Feedback.previewDiagnostics")
        StacioDesignSystem.styleSheetButton(previewDiagnosticsButton)
        let diagnosticsControls = NSStackView()
        diagnosticsControls.orientation = .horizontal
        diagnosticsControls.spacing = 8
        diagnosticsControls.alignment = .centerY
        diagnosticsControls.addArrangedSubview(includeDiagnosticsCheckbox)
        diagnosticsControls.addArrangedSubview(previewDiagnosticsButton)
        let diagnosticsStack = NSStackView()
        diagnosticsStack.orientation = .vertical
        diagnosticsStack.alignment = .leading
        diagnosticsStack.spacing = 8
        diagnosticsStack.addArrangedSubview(diagnosticsControls)
        diagnosticsStack.addArrangedSubview(diagnosticsLabel)
        stack.addArrangedSubview(labeledBlock(label: L10n.ProductOps.feedbackDiagnostics, control: diagnosticsStack))

        statusLabel.setAccessibilityIdentifier("Stacio.Feedback.status")
        statusLabel.textColor = StacioDesignSystem.theme.secondaryTextColor
        statusLabel.maximumNumberOfLines = 0
        stack.addArrangedSubview(statusLabel)

        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.alignment = .centerY
        copyErrorButton.target = self
        copyErrorButton.action = #selector(copyErrorPressed(_:))
        copyErrorButton.isHidden = true
        copyErrorButton.setAccessibilityIdentifier("Stacio.Feedback.copyError")
        StacioDesignSystem.styleSheetButton(copyErrorButton)
        submitButton.target = self
        submitButton.action = #selector(submitPressed(_:))
        submitButton.setAccessibilityIdentifier("Stacio.Feedback.submit")
        StacioDesignSystem.styleSheetButton(submitButton, isDefault: true)
        buttons.addArrangedSubview(copyErrorButton)
        buttons.addArrangedSubview(NSView())
        buttons.addArrangedSubview(submitButton)
        stack.addArrangedSubview(buttons)
        buttons.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -28),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 28),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -24)
        ])
        return root
    }
}

@MainActor
public final class UpdatePromptWindowController: NSWindowController {
    private let configuration: ProductOpsConfiguration?
    private let checker: UpdateChecking?
    private let urlOpener: ProductOpsURLOpening
    private let sparkleChecker: SparkleUpdateChecking?
    private weak var actionHandler: SparkleUpdateActionHandling?

    private let statusLabel = NSTextField(labelWithString: "")
    private let detailsLabel = NSTextField(labelWithString: "")
    private let releaseNotesView = NSTextView()
    private let checkButton = NSButton(title: L10n.ProductOps.checkUpdates, target: nil, action: nil)
    private let downloadButton = NSButton(title: L10n.ProductOps.openDownloadPage, target: nil, action: nil)
    private let laterButton = NSButton(title: L10n.ProductOps.updateLater, target: nil, action: nil)
    private let skipButton = NSButton(title: L10n.ProductOps.updateSkipVersion, target: nil, action: nil)
    private var pendingDownloadURL: URL?
    private var pendingSparkleUpdate: SparkleUpdatePromptInfo?

    public convenience init(
        configuration: ProductOpsConfiguration,
        checker: UpdateChecking? = nil,
        urlOpener: ProductOpsURLOpening? = nil
    ) {
        self.init(
            configuration: configuration,
            checker: checker ?? UpdateCheckService(configuration: configuration),
            urlOpener: urlOpener ?? WorkspaceProductOpsURLOpener(),
            sparkleChecker: nil,
            actionHandler: nil
        )
    }

    public convenience init(
        sparkleChecker: SparkleUpdateChecking,
        actionHandler: SparkleUpdateActionHandling?
    ) {
        self.init(
            configuration: nil,
            checker: nil,
            urlOpener: WorkspaceProductOpsURLOpener(),
            sparkleChecker: sparkleChecker,
            actionHandler: actionHandler
        )
    }

    private init(
        configuration: ProductOpsConfiguration?,
        checker: UpdateChecking?,
        urlOpener: ProductOpsURLOpening,
        sparkleChecker: SparkleUpdateChecking?,
        actionHandler: SparkleUpdateActionHandling?
    ) {
        self.configuration = configuration
        self.checker = checker
        self.urlOpener = urlOpener
        self.sparkleChecker = sparkleChecker
        self.actionHandler = actionHandler
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 430),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.ProductOps.updateTitle
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.contentView = makeContentView()
        renderInitialState()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func renderStatusForTesting(_ status: UpdateCheckStatus) {
        render(status)
    }

    func renderFailureForTesting(_ message: String) {
        renderFailure(message)
    }

    func renderManualStateForTesting(_ state: SparkleManualUpdateCheckState) {
        renderManualState(state)
    }

    public func beginManualCheck(_ sender: Any?) {
        guard let sparkleChecker else {
            checkPressed(sender)
            return
        }
        sparkleChecker.checkForUpdateInformation(sender) { [weak self] state in
            self?.renderManualState(state)
        }
    }

    @objc private func checkPressed(_ sender: Any?) {
        if sparkleChecker != nil {
            beginManualCheck(sender)
            return
        }
        guard let checker else {
            renderFailure("更新检查器不可用。")
            return
        }
        statusLabel.textColor = StacioDesignSystem.theme.secondaryTextColor
        statusLabel.stringValue = L10n.ProductOps.updateChecking
        checkButton.isEnabled = false
        downloadButton.isHidden = true
        pendingDownloadURL = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                let status = try await checker.checkForUpdates()
                render(status)
            } catch {
                renderFailure(error.localizedDescription)
            }
            checkButton.isEnabled = true
        }
    }

    @objc private func downloadPressed(_ sender: Any?) {
        if let pendingSparkleUpdate {
            actionHandler?.downloadUpdate(pendingSparkleUpdate)
            close()
            return
        }
        guard let pendingDownloadURL else {
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.ProductOps.updateConfirmTitle
        alert.informativeText = L10n.ProductOps.updateConfirmMessage
        alert.addButton(withTitle: L10n.ProductOps.openDownloadPage)
        alert.addButton(withTitle: L10n.Common.cancel)
        guard alert.runModal() == .alertFirstButtonReturn else {
            return
        }
        urlOpener.open(pendingDownloadURL)
    }

    @objc private func laterPressed(_ sender: Any?) {
        guard let pendingSparkleUpdate else {
            return
        }
        actionHandler?.remindLater(pendingSparkleUpdate)
        close()
    }

    @objc private func skipPressed(_ sender: Any?) {
        guard let pendingSparkleUpdate else {
            return
        }
        actionHandler?.skip(pendingSparkleUpdate)
        close()
    }

    private func renderInitialState() {
        statusLabel.textColor = StacioDesignSystem.theme.secondaryTextColor
        if let configuration {
            statusLabel.stringValue = "\(L10n.ProductOps.updateInitial)\n通道：\(configuration.effectiveUpdateChannel.displayName)"
        } else {
            statusLabel.stringValue = L10n.ProductOps.updateInitial
        }
        detailsLabel.stringValue = ""
        releaseNotesView.string = ""
        downloadButton.isHidden = true
        laterButton.isHidden = true
        skipButton.isHidden = true
        pendingDownloadURL = nil
        pendingSparkleUpdate = nil
    }

    private func render(_ status: UpdateCheckStatus) {
        switch status {
        case .upToDate:
            statusLabel.textColor = StacioDesignSystem.theme.successColor
            statusLabel.stringValue = L10n.ProductOps.updateUpToDate
            releaseNotesView.string = ""
            downloadButton.isHidden = true
            laterButton.isHidden = true
            skipButton.isHidden = true
            pendingDownloadURL = nil
        case .updateAvailable(let update):
            statusLabel.textColor = StacioDesignSystem.theme.warningColor
            statusLabel.stringValue = L10n.ProductOps.updateAvailable(version: update.version, build: update.build)
            renderReleaseNotes(update.releaseNotes)
            pendingDownloadURL = update.artifactURL
            downloadButton.isHidden = update.artifactURL == nil
        case .appcastUnavailable(let message):
            renderFailure("Appcast 不可用：\(message)")
        case .noVersionInAppcast:
            renderFailure("Appcast 未包含可用版本。")
        case .signatureFailure(let message):
            renderFailure("更新签名校验失败：\(message)")
        case .downloadFailure(let message):
            renderFailure("更新下载失败：\(message)")
        }
    }

    private func renderManualState(_ state: SparkleManualUpdateCheckState) {
        pendingDownloadURL = nil
        switch state {
        case .checking:
            statusLabel.textColor = StacioDesignSystem.theme.secondaryTextColor
            statusLabel.stringValue = L10n.ProductOps.updateChecking
            detailsLabel.stringValue = ""
            releaseNotesView.string = ""
            pendingSparkleUpdate = nil
            setSparkleActionButtonsHidden(true)
            checkButton.isEnabled = false
        case .upToDate:
            statusLabel.textColor = StacioDesignSystem.theme.successColor
            statusLabel.stringValue = L10n.ProductOps.updateUpToDate
            detailsLabel.stringValue = ""
            releaseNotesView.string = ""
            pendingSparkleUpdate = nil
            setSparkleActionButtonsHidden(true)
            checkButton.isEnabled = true
        case .available(let update):
            statusLabel.textColor = StacioDesignSystem.theme.warningColor
            statusLabel.stringValue = L10n.ProductOps.updateAvailable(version: update.version, build: update.build)
            detailsLabel.stringValue = Self.updateDetailsText(update)
            renderReleaseNotes(update.releaseNotes)
            pendingSparkleUpdate = update
            downloadButton.title = L10n.ProductOps.updateDownload
            setSparkleActionButtonsHidden(false)
            checkButton.isEnabled = true
        case .failed(let message):
            statusLabel.textColor = StacioDesignSystem.theme.dangerColor
            statusLabel.stringValue = L10n.ProductOps.updateFailedPrefix + message
            detailsLabel.stringValue = ""
            releaseNotesView.string = ""
            pendingSparkleUpdate = nil
            setSparkleActionButtonsHidden(true)
            checkButton.isEnabled = true
        }
    }

    private func setSparkleActionButtonsHidden(_ hidden: Bool) {
        downloadButton.isHidden = hidden
        laterButton.isHidden = hidden
        skipButton.isHidden = hidden
    }

    private static func updateDetailsText(_ update: SparkleUpdatePromptInfo) -> String {
        var parts = ["Version \(update.version)", "Build \(update.build)"]
        if let packageSize = update.packageSize {
            let clampedSize = Int64(min(packageSize, UInt64(Int64.max)))
            parts.append(ByteCountFormatter.string(fromByteCount: clampedSize, countStyle: .file))
        }
        return parts.joined(separator: "  ·  ")
    }

    private func renderReleaseNotes(_ releaseNotes: String) {
        let displayText = releaseNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? L10n.ProductOps.updateReleaseNotesUnavailable
            : releaseNotes
        releaseNotesView.textStorage?.setAttributedString(
            UpdateReleaseNotesRenderer.attributedString(
                from: displayText,
                baseFont: .systemFont(ofSize: NSFont.systemFontSize),
                textColor: StacioDesignSystem.theme.primaryTextColor
            )
        )
        releaseNotesView.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }

    private func renderFailure(_ message: String) {
        statusLabel.textColor = StacioDesignSystem.theme.dangerColor
        statusLabel.stringValue = L10n.ProductOps.updateFailedPrefix + message
        detailsLabel.stringValue = ""
        releaseNotesView.string = ""
        downloadButton.isHidden = true
        laterButton.isHidden = true
        skipButton.isHidden = true
        pendingDownloadURL = nil
        pendingSparkleUpdate = nil
    }

    private func makeContentView() -> NSView {
        let root = StacioAppearanceRefreshView()
        root.translatesAutoresizingMaskIntoConstraints = false
        StacioDesignSystem.applyInspectorContentSurface(root)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        stack.addArrangedSubview(header(title: L10n.ProductOps.updateTitle, subtitle: L10n.ProductOps.updateInitial))
        statusLabel.setAccessibilityIdentifier("Stacio.Update.status")
        statusLabel.maximumNumberOfLines = 0
        stack.addArrangedSubview(statusLabel)

        detailsLabel.setAccessibilityIdentifier("Stacio.Update.details")
        detailsLabel.maximumNumberOfLines = 0
        detailsLabel.textColor = StacioDesignSystem.theme.secondaryTextColor
        stack.addArrangedSubview(detailsLabel)

        let notesScroll = NSScrollView()
        notesScroll.hasVerticalScroller = true
        notesScroll.borderType = .bezelBorder
        notesScroll.translatesAutoresizingMaskIntoConstraints = false
        releaseNotesView.isEditable = false
        releaseNotesView.font = .systemFont(ofSize: NSFont.systemFontSize)
        releaseNotesView.textColor = StacioDesignSystem.theme.primaryTextColor
        releaseNotesView.setAccessibilityIdentifier("Stacio.Update.releaseNotes")
        notesScroll.documentView = releaseNotesView
        stack.addArrangedSubview(labeledBlock(label: L10n.ProductOps.releaseNotes, control: notesScroll))
        NSLayoutConstraint.activate([
            notesScroll.widthAnchor.constraint(equalToConstant: 500),
            notesScroll.heightAnchor.constraint(equalToConstant: 180)
        ])

        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.alignment = .centerY
        checkButton.target = self
        checkButton.action = #selector(checkPressed(_:))
        checkButton.setAccessibilityIdentifier("Stacio.Update.check")
        StacioDesignSystem.styleSheetButton(checkButton, isDefault: true)
        downloadButton.target = self
        downloadButton.action = #selector(downloadPressed(_:))
        downloadButton.setAccessibilityIdentifier("Stacio.Update.download")
        StacioDesignSystem.styleSheetButton(downloadButton)
        laterButton.target = self
        laterButton.action = #selector(laterPressed(_:))
        laterButton.setAccessibilityIdentifier("Stacio.Update.later")
        StacioDesignSystem.styleSheetButton(laterButton)
        skipButton.target = self
        skipButton.action = #selector(skipPressed(_:))
        skipButton.setAccessibilityIdentifier("Stacio.Update.skip")
        StacioDesignSystem.styleSheetButton(skipButton)
        buttons.addArrangedSubview(NSView())
        buttons.addArrangedSubview(skipButton)
        buttons.addArrangedSubview(laterButton)
        buttons.addArrangedSubview(downloadButton)
        buttons.addArrangedSubview(checkButton)
        stack.addArrangedSubview(buttons)
        buttons.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -28),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 28),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -24)
        ])
        return root
    }
}

private extension Collection {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
