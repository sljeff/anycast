import UIKit
import AnycastKit

/// Lightweight dark bottom sheet for keeping a transcript passage as a
/// Moment or editing an existing Moment's personal note. Saves, edits, and
/// deletes are routed through the app-owned `MomentsWriteQueue`, and feedback
/// appears only after the queued mutation commits (or fails).
final class MomentNoteComposerSheetViewController: UIViewController, UITextViewDelegate {

    enum Mode {
        case create(Moment)
        case edit(Moment)
    }

    private enum Layout {
        static let horizontal: CGFloat = Spacing.pageH
        static let topInset: CGFloat = Spacing.pageHeader
        static let bottomInset: CGFloat = Spacing.pageH
        static let noteMinHeight: CGFloat = 104
        static let artworkBarWidth: CGFloat = 2.5
    }

    private(set) var mode: Mode
    let openingSession: MomentsWriteSession
    private let context: UIContext
    private let writeQueue: MomentsWriteQueue
    private let onFinish: (() -> Void)?
    private(set) var isInvalidated = false
    private(set) var pendingDuplicateMoment: Moment?
    var resolvedDuplicateID: UUID? { pendingDuplicateMoment?.id }
    private(set) var duplicateAlert: UIAlertController?
    private var uidObserverToken: UUID?

    // Internal read-only hooks for hosted tests.
    let noteTextView = UITextView()
    let saveButton = UIButton(type: .system)
    let deleteButton = UIButton(type: .system)
    let cancelButton = UIButton(type: .system)
    let placeholderLabel = UILabel()

    private let titleLabel = UILabel()
    private let summaryLabel = UILabel()
    private let passageLabel = UILabel()
    private let accentBar = UIView()
    private let scrollView = UIScrollView()
    private let contentStack = UIStackView()
    private let actionsStack = UIStackView()
    private var isSubmitting = false

    var currentMoment: Moment {
        switch mode {
        case .create(let moment), .edit(let moment):
            return moment
        }
    }

    var isEditingExisting: Bool {
        if case .edit = mode { return true }
        return false
    }

    init(
        context: UIContext,
        mode: Mode,
        writeQueue: MomentsWriteQueue? = nil,
        session: MomentsWriteSession? = nil,
        onFinish: (() -> Void)? = nil
    ) {
        self.context = context
        self.mode = mode
        let resolvedQueue = writeQueue ?? context.momentsWriteQueue
        self.writeQueue = resolvedQueue
        self.openingSession = session ?? resolvedQueue.currentSession()
        self.onFinish = onFinish
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .pageSheet
        if let sheet = sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
            sheet.prefersScrollingExpandsWhenScrolledToEdge = false
        }
        overrideUserInterfaceStyle = .dark
    }

    convenience init(
        context: UIContext,
        moment: Moment,
        isEditingExisting: Bool = false,
        writeQueue: MomentsWriteQueue? = nil,
        onFinish: (() -> Void)? = nil
    ) {
        self.init(
            context: context,
            mode: isEditingExisting ? .edit(moment) : .create(moment),
            writeQueue: writeQueue,
            onFinish: onFinish
        )
    }

    convenience init(
        context: UIContext,
        moment: Moment,
        editing: Bool,
        writeQueue: MomentsWriteQueue? = nil,
        onFinish: (() -> Void)? = nil
    ) {
        self.init(
            context: context,
            mode: editing ? .edit(moment) : .create(moment),
            writeQueue: writeQueue,
            onFinish: onFinish
        )
    }

    convenience init(
        context: UIContext,
        draft: Moment,
        existingMoment: Moment? = nil,
        writeQueue: MomentsWriteQueue? = nil,
        onFinish: (() -> Void)? = nil
    ) {
        self.init(
            context: context,
            mode: existingMoment.map(Mode.edit) ?? .create(draft),
            writeQueue: writeQueue,
            onFinish: onFinish
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        if let uidObserverToken {
            MainActor.assumeIsolated {
                context.auth.removeUIDObserver(uidObserverToken)
            }
        }
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        Theme.installPlayerBase(on: view)
        buildChrome()
        configureContent()
        uidObserverToken = context.auth.addUIDObserver { [weak self] _ in
            self?.handleAuthTransition()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        handleAuthTransition()
    }

    private func handleAuthTransition() {
        guard !isInvalidated else { return }
        guard writeQueue.isCurrent(openingSession) else {
            invalidateAndDismiss()
            return
        }
    }

    /// A UID transition invalidates every in-flight submission from this
    /// sheet: disable controls, close any duplicate offer, and dismiss
    /// without calling `onFinish`.
    func invalidateAndDismiss() {
        guard !isInvalidated else { return }
        isInvalidated = true
        saveButton.isEnabled = false
        deleteButton.isEnabled = false
        cancelButton.isEnabled = false
        duplicateAlert?.dismiss(animated: false)
        duplicateAlert = nil
        dismissComposer(notify: false, animated: false)
    }

    private func buildChrome() {
        let grabberSpacer = UIView()
        grabberSpacer.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = TypographyV2.emphasis.font()
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = Theme.playerText
        titleLabel.text = isEditingExisting ? "Edit Moment" : "New Moment"
        titleLabel.numberOfLines = 1
        titleLabel.accessibilityTraits = .header

        summaryLabel.font = TypographyV2.meta.font()
        summaryLabel.adjustsFontForContentSizeCategory = true
        summaryLabel.textColor = Theme.playerSecondary
        summaryLabel.numberOfLines = 1

        passageLabel.font = TypographyV2.body.font()
        passageLabel.adjustsFontForContentSizeCategory = true
        passageLabel.textColor = Theme.playerText
        passageLabel.numberOfLines = 0

        accentBar.backgroundColor = Theme.primary
        accentBar.layer.cornerRadius = Layout.artworkBarWidth / 2
        accentBar.layer.cornerCurve = .continuous
        accentBar.translatesAutoresizingMaskIntoConstraints = false
        accentBar.setContentHuggingPriority(.required, for: .horizontal)
        accentBar.setContentCompressionResistancePriority(.required, for: .horizontal)

        let passageRow = UIStackView(arrangedSubviews: [accentBar, passageLabel])
        passageRow.axis = .horizontal
        passageRow.alignment = .fill
        passageRow.spacing = Spacing.gap

        let passageCard = UIView()
        passageCard.backgroundColor = Theme.playerText.withAlphaComponent(0.06)
        passageCard.layer.cornerRadius = Radius.md
        passageCard.layer.cornerCurve = .continuous
        passageRow.translatesAutoresizingMaskIntoConstraints = false
        passageCard.addSubview(passageRow)
        NSLayoutConstraint.activate([
            accentBar.widthAnchor.constraint(equalToConstant: Layout.artworkBarWidth),
            passageRow.topAnchor.constraint(equalTo: passageCard.topAnchor, constant: Spacing.gap),
            passageRow.bottomAnchor.constraint(equalTo: passageCard.bottomAnchor, constant: -Spacing.gap),
            passageRow.leadingAnchor.constraint(equalTo: passageCard.leadingAnchor, constant: Spacing.gap),
            passageRow.trailingAnchor.constraint(equalTo: passageCard.trailingAnchor, constant: -Spacing.gap),
        ])

        noteTextView.font = TypographyV2.body.font()
        noteTextView.adjustsFontForContentSizeCategory = true
        noteTextView.textColor = Theme.playerText
        noteTextView.tintColor = Theme.primary
        noteTextView.backgroundColor = Theme.playerText.withAlphaComponent(0.06)
        noteTextView.layer.cornerRadius = Radius.md
        noteTextView.layer.cornerCurve = .continuous
        noteTextView.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
        noteTextView.textContainer.lineFragmentPadding = 6
        noteTextView.isScrollEnabled = true
        noteTextView.delegate = self
        noteTextView.accessibilityLabel = "Note"
        noteTextView.accessibilityHint = "Add an optional note"
        noteTextView.translatesAutoresizingMaskIntoConstraints = false
        noteTextView.heightAnchor.constraint(greaterThanOrEqualToConstant: Layout.noteMinHeight).isActive = true

        placeholderLabel.font = TypographyV2.body.font()
        placeholderLabel.adjustsFontForContentSizeCategory = true
        placeholderLabel.textColor = Theme.playerSecondary.withAlphaComponent(0.65)
        placeholderLabel.text = "Add a note (optional)"
        placeholderLabel.isUserInteractionEnabled = false
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        noteTextView.addSubview(placeholderLabel)
        NSLayoutConstraint.activate([
            placeholderLabel.leadingAnchor.constraint(equalTo: noteTextView.leadingAnchor, constant: 16),
            placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: noteTextView.trailingAnchor, constant: -16),
            placeholderLabel.topAnchor.constraint(equalTo: noteTextView.topAnchor, constant: 12),
        ])

        let noteLabel = UILabel()
        noteLabel.text = "Note"
        noteLabel.font = TypographyV2.meta.font()
        noteLabel.adjustsFontForContentSizeCategory = true
        noteLabel.textColor = Theme.playerSecondary
        noteLabel.accessibilityTraits = .header

        contentStack.axis = .vertical
        contentStack.spacing = Spacing.gap
        contentStack.alignment = .fill
        for view in [titleLabel, summaryLabel, passageCard, noteLabel, noteTextView] {
            contentStack.addArrangedSubview(view)
        }
        contentStack.setCustomSpacing(Spacing.xs, after: titleLabel)
        contentStack.setCustomSpacing(Spacing.md, after: summaryLabel)
        contentStack.setCustomSpacing(Spacing.sm, after: noteLabel)

        contentStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.keyboardDismissMode = .interactive
        scrollView.alwaysBounceVertical = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.addSubview(contentStack)

        configureActions()
        actionsStack.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(scrollView)
        view.addSubview(actionsStack)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: Layout.topInset),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: actionsStack.topAnchor, constant: -Spacing.gap),

            contentStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            contentStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            contentStack.leadingAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: Layout.horizontal
            ),
            contentStack.trailingAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -Layout.horizontal
            ),
            contentStack.widthAnchor.constraint(
                equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -2 * Layout.horizontal
            ),

            actionsStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: Layout.horizontal),
            actionsStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -Layout.horizontal),
            actionsStack.bottomAnchor.constraint(
                equalTo: view.keyboardLayoutGuide.topAnchor, constant: -Layout.bottomInset
            ),
        ])
    }

    private func configureActions() {
        var cancel = UIButton.Configuration.plain()
        cancel.title = "Cancel"
        cancel.baseForegroundColor = Theme.playerSecondary
        cancel.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14)
        cancel.titleTextAttributesTransformer = Self.emphasisTransformer
        cancelButton.configuration = cancel
        cancelButton.accessibilityLabel = "Cancel"
        cancelButton.addAction(UIAction { [weak self] _ in
            self?.dismissComposer(notify: false)
        }, for: .touchUpInside)

        var save = UIButton.Configuration.filled()
        save.title = "Save Moment"
        save.baseBackgroundColor = Theme.primary
        save.baseForegroundColor = Theme.onPrimary
        save.cornerStyle = .capsule
        save.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 20, bottom: 12, trailing: 20)
        save.titleTextAttributesTransformer = Self.emphasisTransformer
        saveButton.configuration = save
        saveButton.accessibilityLabel = "Save Moment"
        saveButton.addAction(UIAction { [weak self] _ in
            self?.saveTapped()
        }, for: .touchUpInside)

        var delete = UIButton.Configuration.plain()
        delete.title = "Delete"
        delete.image = AppIcons.delete
        delete.imagePadding = 5
        delete.baseForegroundColor = Theme.error
        delete.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8)
        delete.titleTextAttributesTransformer = Self.emphasisTransformer
        deleteButton.configuration = delete
        deleteButton.accessibilityLabel = "Delete"
        deleteButton.accessibilityHint = "Deletes this Moment"
        deleteButton.isHidden = !isEditingExisting
        deleteButton.addAction(UIAction { [weak self] _ in
            self?.deleteTapped()
        }, for: .touchUpInside)

        actionsStack.axis = .horizontal
        actionsStack.alignment = .center
        actionsStack.spacing = Spacing.gap
        if isEditingExisting {
            actionsStack.addArrangedSubview(deleteButton)
        }
        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        actionsStack.addArrangedSubview(cancelButton)
        actionsStack.addArrangedSubview(spacer)
        actionsStack.addArrangedSubview(saveButton)
        for button in [cancelButton, saveButton, deleteButton] {
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            button.addPressFeedback()
        }
    }

    private func configurePassage(_ moment: Moment) {
        passageLabel.text = moment.text
        passageLabel.accessibilityLabel = moment.text
        let lineCount = max(
            1,
            moment.text
                .split(separator: "\n", omittingEmptySubsequences: true)
                .filter { !String($0).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .count
        )
        let summary = TranscriptSelectionSummary.Content(
            lineCount: lineCount,
            startMilliseconds: moment.startMilliseconds,
            endMilliseconds: moment.endMilliseconds
        )
        summaryLabel.text = summary.text
        summaryLabel.accessibilityLabel = summary.accessibilityText
    }

    private func configureContent() {
        let moment = currentMoment
        configurePassage(moment)
        if case .edit(let existing) = mode, let note = existing.note {
            noteTextView.text = note
        }
        placeholderLabel.isHidden = !noteTextView.text.isEmpty
        deleteButton.isHidden = !isEditingExisting
    }

    private static var emphasisTransformer: UIConfigurationTextAttributesTransformer {
        UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = TypographyV2.emphasis.font(maximumPointSize: 24)
            return outgoing
        }
    }

    // MARK: - TextView delegate

    func textViewDidChange(_ textView: UITextView) {
        placeholderLabel.isHidden = !textView.text.isEmpty
    }

    // MARK: - Actions

    private var trimmedNote: String? {
        let trimmed = noteTextView.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func setSubmitting(_ submitting: Bool) {
        isSubmitting = submitting
        saveButton.isEnabled = !submitting
        deleteButton.isEnabled = !submitting
        cancelButton.isEnabled = !submitting
        saveButton.alpha = submitting ? 0.55 : 1
    }

    private func saveTapped() {
        guard !isSubmitting else { return }
        guard !isInvalidated, writeQueue.isCurrent(openingSession) else {
            invalidateAndDismiss()
            return
        }
        view.endEditing(true)
        setSubmitting(true)
        let note = trimmedNote
        switch mode {
        case .create(var draft):
            draft.note = note
            let task = writeQueue.add(draft, session: openingSession)
            Task { @MainActor [weak self] in
                let result = await task.value
                guard let self, !self.isInvalidated else { return }
                self.setSubmitting(false)
                switch result {
                case .success(let addResult):
                    switch addResult {
                    case .added:
                        self.finish("Moment kept")
                    case .duplicate:
                        self.handleDuplicateMoment()
                    case .failed:
                        self.showToast("Couldn't keep this moment")
                    }
                case .failure:
                    self.showToast("Couldn't keep this moment")
                }
            }
        case .edit(let existing):
            let task = writeQueue.updateNote(
                id: existing.id, note: note, session: openingSession
            )
            Task { @MainActor [weak self] in
                let result = await task.value
                guard let self, !self.isInvalidated else { return }
                self.setSubmitting(false)
                switch result {
                case .success(let updated):
                    if updated {
                        self.finish("Moment updated")
                    } else {
                        self.showToast("Couldn't save this moment")
                    }
                case .failure:
                    self.showToast("Couldn't save this moment")
                }
            }
        }
    }

    private func deleteTapped() {
        guard !isSubmitting, case .edit(let existing) = mode else { return }
        guard !isInvalidated, writeQueue.isCurrent(openingSession) else {
            invalidateAndDismiss()
            return
        }
        view.endEditing(true)
        setSubmitting(true)
        let task = writeQueue.remove(id: existing.id, session: openingSession)
        Task { @MainActor [weak self] in
            let result = await task.value
            guard let self, !self.isInvalidated else { return }
            self.setSubmitting(false)
            switch result {
            case .success(let removed):
                if removed {
                    self.finish("Moment removed")
                } else {
                    self.showToast("Couldn't remove this moment")
                }
            case .failure:
                self.showToast("Couldn't remove this moment")
            }
        }
    }

    /// A `.duplicate` result never claims a Moment was created. The typed
    /// note draft stays in place while we resolve the existing Moment UUID
    /// and offer to edit it.
    private func handleDuplicateMoment() {
        guard case .create(let draft) = mode else { return }
        setSubmitting(true)
        let task = writeQueue.findDuplicate(of: draft, session: openingSession)
        Task { @MainActor [weak self] in
            let result = await task.value
            guard let self, !self.isInvalidated else { return }
            self.setSubmitting(false)
            switch result {
            case .success(let existing?):
                self.presentDuplicateOffer(existing: existing)
            case .success(nil):
                self.showToast("Moment already exists")
            case .failure:
                self.showToast("Couldn't keep this moment")
            }
        }
    }

    private func presentDuplicateOffer(existing: Moment) {
        guard !isInvalidated else { return }
        pendingDuplicateMoment = existing
        let alert = UIAlertController(
            title: "Moment already exists",
            message: "This passage is already saved. Edit the existing Moment instead?",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Edit Existing Moment", style: .default) { [weak self] _ in
            self?.duplicateAlert = nil
            self?.resolveDuplicateByEditingExisting()
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            self?.duplicateAlert = nil
        })
        duplicateAlert = alert
        if presentingViewController != nil || view.window != nil {
            present(alert, animated: true)
        }
    }

    /// Transitions this sheet from create to edit for the resolved duplicate
    /// while preserving the user's entered note draft.
    func resolveDuplicateByEditingExisting() {
        guard !isInvalidated, let existing = pendingDuplicateMoment else { return }
        mode = .edit(existing)
        titleLabel.text = "Edit Moment"
        configurePassage(existing)
        deleteButton.isHidden = false
        if !actionsStack.arrangedSubviews.contains(deleteButton) {
            actionsStack.insertArrangedSubview(deleteButton, at: 0)
        }
        // A zero-input create draft leaves the note empty. When switching to
        // edit the resolved duplicate, seed the field with the stored note so
        // saving unchanged cannot wipe it; a user-typed draft is retained.
        if noteTextView.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let storedNote = existing.note {
            noteTextView.text = storedNote
        }
        placeholderLabel.isHidden = !noteTextView.text.isEmpty
        setSubmitting(false)
    }

    private func finish(_ toast: String) {
        showToast(toast)
        dismissComposer(notify: true)
    }

    private func dismissComposer(notify: Bool, animated: Bool = true) {
        let finish = notify ? onFinish : nil
        if let presenting = presentingViewController {
            presenting.dismiss(animated: animated) {
                finish?()
            }
        } else if presentedViewController != nil {
            dismiss(animated: animated) {
                finish?()
            }
        } else {
            finish?()
        }
    }

    private func showToast(_ message: String) {
        guard let window = view.window ?? presentingViewController?.view.window else { return }
        ToastPresenter.shared.show(message, in: window, duration: 2)
    }
}
