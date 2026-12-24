// R20 production timeline presentation. Reads ONLY in-memory RunGate receipts.
// No status-file scrape, prompt/error content, AX, voice capture, logs, network,
// persistent storage, or independent executor. Controls are explicit and
// revalidated at the AppDelegate's existing exact-run boundary.
import AppKit
import SwiftUI

enum RunReceiptText {
    static func route(_ route: RunRoute) -> String {
        switch route {
        case .pending: return "Preparing"
        case .agent: return "Agent!"
        case .text: return "Text-only"
        case .local: return "Local"
        case .screen: return "Screen helper"
        case .web: return "Web helper"
        }
    }

    static func title(_ receipt: RunReceipt) -> String {
        switch receipt.kind {
        case .submissionAccepted: return "Local submission accepted"
        case .routeSelected: return "Route selected"
        case .dispatchAttempted: return "Dispatch attempt recorded"
        case .agentTransportAccepted: return "AXConfirm accepted"
        case .backendQueueReported: return "Backend reported queued"
        case .backendExecutionReported: return "Backend reported executing"
        case .textRouteStarted: return "Text route prepared"
        case .providerConsentAccepted: return "User approved provider request"
        case .providerAttemptObserved: return "Provider request attempt reported"
        case .localExecutionStarted: return "Local operation started"
        case .helperExecutionStarted: return "Helper operation started"
        case .executionPhaseRecorded: return "Local phase changed"
        case .terminalRecorded: return receipt.route == .agent ? "Correlated terminal observed" : "Run completion recorded"
        case .blockedBeforeDispatch: return "Blocked before dispatch"
        case .blockedKnownTerminal: return "Blocked or failed after attempt"
        case .outcomeUncertain: return "Outcome unconfirmed"
        case .stopRequested: return "Stop requested"
        case .cancellationHandling: return "Cancellation handling started"
        case .cancellationConfirmed: return "Cancellation confirmed"
        case .cancellationUnconfirmed: return "Stop outcome unconfirmed"
        case .interlockReleased: return "Submission interlock released"
        case .localTextWorkerReturned: return "Local text worker returned"
        case .trackerResetUnknown: return "Local tracker reset"
        case .voiceSteeringUnavailable: return "Voice steering unavailable"
        case .textSteeringUnavailable: return "Text steering unavailable"
        case .pauseUnavailable: return "Pause unavailable"
        }
    }

    static func detail(_ receipt: RunReceipt) -> String {
        switch receipt.kind {
        case .submissionAccepted:
            return "The local single-flight gate admitted this task. Nothing is confirmed sent."
        case .routeSelected:
            return "The selected executor is \(route(receipt.route)); this alone is not consent or dispatch."
        case .dispatchAttempted:
            return "The exact dispatch boundary was reached. Delivery and effects are not yet confirmed."
        case .agentTransportAccepted:
            return "Scoped AXConfirm returned success. Backend execution and its result are not proven by this receipt."
        case .backendQueueReported, .backendExecutionReported:
            return "Exact-run backend status report. Not independent proof of a tool action or its result."
        case .textRouteStarted:
            return "The local text route began. Explicit provider approval and transmission are separate."
        case .providerConsentAccepted:
            return "The user reviewed the outgoing text and provider route. This is not a network receipt."
        case .providerAttemptObserved:
            return "Reported by the exact returning local worker. This timestamp is observation time, not remote receipt time."
        case .localExecutionStarted, .helperExecutionStarted:
            return "Local operation entered its execution phase. Await its actual outcome."
        case .executionPhaseRecorded:
            return "The local coordinator recorded the phase; no external effect is asserted."
        case .terminalRecorded:
            return receipt.route == .agent
                ? "A matching terminal result arrived. Individual desktop actions were not independently verified."
                : "The exact local route reported completion. Do not infer unrelated effects."
        case .blockedBeforeDispatch:
            return "The gate reports a known block before a dispatch attempt. No automatic retry."
        case .blockedKnownTerminal:
            return "The exact route reported failure or a block after an attempt. Partial effects may have occurred."
        case .outcomeUncertain:
            return "The route could not confirm the outcome. Review before another action; no blind replay."
        case .stopRequested:
            return "The user claimed this exact run's single Stop request. Cancellation is not yet confirmed."
        case .cancellationHandling:
            return "The local route entered cancellation handling. Wait for confirmation."
        case .cancellationConfirmed:
            return "The exact route's cancellation confirmation was recorded."
        case .cancellationUnconfirmed:
            return "Only a local stop or an uncertain upstream outcome is known. Do not assume effects ceased."
        case .interlockReleased:
            return "The local submission interlock was reconciled. The prior result or cancellation is still unknown."
        case .localTextWorkerReturned:
            return "The exact local worker ended; the provider may still have processed or charged a request."
        case .trackerResetUnknown:
            return "The local tracker was reset. No prior task result has been inferred."
        case .voiceSteeringUnavailable, .textSteeringUnavailable, .pauseUnavailable:
            return "No verified same-run protocol is available. No instruction, pause, or resume was sent."
        }
    }

    static func symbol(_ kind: RunReceiptKind) -> String {
        switch kind {
        case .outcomeUncertain, .cancellationUnconfirmed, .trackerResetUnknown: return "exclamationmark.triangle"
        case .blockedBeforeDispatch, .blockedKnownTerminal: return "nosign"
        case .stopRequested, .cancellationHandling: return "stop.circle"
        case .cancellationConfirmed: return "checkmark.circle"
        case .terminalRecorded: return "doc.text"
        case .voiceSteeringUnavailable, .textSteeringUnavailable, .pauseUnavailable: return "lock"
        default: return "clock"
        }
    }

    static func compactReceipts(_ snapshot: RunTimelineSnapshot, exactCurrent: Bool) -> [RunReceipt] {
        guard exactCurrent, let current = snapshot.currentID,
              let record = snapshot.records.last, record.id == current else { return [] }
        return Array(record.receipts.suffix(4))
    }

    static let steeringNotice = "Live text and voice steering, Pause and Resume are unavailable without a verified same-task protocol. Stop or wait for the current task, then review and enter a new request. Nothing is queued or replayed."
}

@MainActor
final class RunTimelineViewModel: ObservableObject {
    @Published private(set) var snapshot: RunTimelineSnapshot
    init(snapshot: RunTimelineSnapshot) { self.snapshot = snapshot }
    func update(_ value: RunTimelineSnapshot) {
        if snapshot != value { snapshot = value }
    }
}

struct RunReceiptTimelineView: View {
    @ObservedObject var model: RunTimelineViewModel
    let requestStop: (UUID) -> Void
    let prepareNewInput: () -> Void
    @State private var selected: UUID?

    private var record: RunTimelineRecord? {
        if let selected, let found = model.snapshot.records.first(where: { $0.id == selected }) { return found }
        return model.snapshot.records.last
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Task Timeline").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Text("Local lifecycle receipts · Session only").foregroundStyle(.secondary)
                }
                Spacer()
                if !model.snapshot.records.isEmpty {
                    Picker("Task", selection: $selected) {
                        Text("Latest task").tag(nil as UUID?)
                        ForEach(Array(model.snapshot.records.reversed())) { item in
                            Text("Task \(item.number) · \(RunReceiptText.route(item.route))").tag(Optional(item.id))
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(maxWidth: 230)
                }
            }
            Divider()
            if let record {
                HStack(alignment: .firstTextBaseline) {
                    Text("Task \(record.number) · \(RunReceiptText.route(record.route))")
                        .font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Text(record.startedAt, style: .time)
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                if record.omittedReceipts > 0 || model.snapshot.omittedRuns > 0 {
                    Text("Older receipts are omitted from this bounded session view.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(record.receipts) { receipt in
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: RunReceiptText.symbol(receipt.kind))
                                    .font(.body).foregroundStyle(.secondary).accessibilityHidden(true)
                                    .frame(width: 18, alignment: .center)
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(alignment: .firstTextBaseline) {
                                        Text(RunReceiptText.title(receipt)).font(.subheadline.weight(.semibold))
                                        Spacer(minLength: 8)
                                        Text(receipt.timestamp, style: .time)
                                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    }
                                    Text(RunReceiptText.detail(receipt))
                                        .font(.callout).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .accessibilityElement(children: .combine)
                            Divider()
                        }
                    }
                    .padding(.trailing, 3)
                }
                .frame(minHeight: 170)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No admitted tasks this session.").font(.headline)
                    Text("A task appears here only when the local RunGate admits it. This is not a replay of old history or private tool traces.")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 180, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 8) {
                Label("Same-task steering unavailable", systemImage: "lock")
                    .font(.subheadline.weight(.semibold))
                Text(RunReceiptText.steeringNotice)
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    if let record, record.id == model.snapshot.currentID {
                        Button("Stop current task", role: .destructive) { requestStop(record.id) }
                            .disabled(!model.snapshot.canRequestStop)
                    }
                    Spacer()
                    Button("Prepare new task…", action: prepareNewInput)
                        .disabled(!model.snapshot.canPrepareNewTask)
                }
                Text("No prompts, tool output, credentials or raw target data are stored here.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(12)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
        }
        .padding(20)
        .frame(minWidth: 530, minHeight: 480)
    }
}

/// User-invoked modeless, nonactivating companion panel. No background focus
/// changes, executor launch, or polling of a remote app; the timer reads only
/// the already-owned bounded in-memory snapshot while the window is visible.
@MainActor
final class RunReceiptTimelineWindowController: NSWindowController, NSWindowDelegate {
    private let model: RunTimelineViewModel
    private let read: () -> RunTimelineSnapshot
    private var timer: Timer?

    init(read: @escaping () -> RunTimelineSnapshot,
         requestStop: @escaping (UUID) -> Void, prepareNewInput: @escaping () -> Void) {
        self.read = read
        self.model = RunTimelineViewModel(snapshot: read())
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 570, height: 510),
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
            backing: .buffered, defer: true)
        panel.title = "SoloDive · Task Timeline"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.contentMinSize = NSSize(width: 530, height: 480)
        panel.contentViewController = NSHostingController(rootView: RunReceiptTimelineView(
            model: model, requestStop: requestStop, prepareNewInput: prepareNewInput))
        super.init(window: panel)
        panel.delegate = self
        panel.center()
    }

    required init?(coder: NSCoder) { nil }

    func showTimeline() {
        model.update(read())
        window?.orderFront(nil) // explicit user selection; no activation
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, self.window?.isVisible == true else { t.invalidate(); return }
                self.model.update(self.read())
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
    }
}
