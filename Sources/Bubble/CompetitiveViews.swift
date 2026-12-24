// Native composable views for owner-wired presentation. No actions besides
// explicit callbacks; no windows, networking, capture, or executor logic here.
import SwiftUI
import AppKit

struct InteractionTimelineView: View {
    let status: InteractionStatus
    let events: [InteractionEvent]
    var resume: (() -> Void)?
    var stop: (() -> Void)?

    private var title: String {
        switch status {
        case .ready: return "Ready"
        case .executing: return "Executing"
        case .draining: return "Pause requested — waiting for current step"
        case .pausedByUser: return "Paused by you"
        case .pausedForSteering: return "Paused — review your instruction"
        case .blockedUnknown: return "Blocked — outcome not confirmed"
        case .stopRequested: return "Stop requested — awaiting confirmation"
        case .stopped: return "Local task closed"
        case .completed: return "Completed"
        }
    }
    private func routeName(_ route: CapabilityRoute) -> String {
        switch route {
        case .applicationAPI: return "App integration"
        case .approvedMCP: return "Approved MCP"
        case .scopedAX: return "Accessibility"
        case .scopedVisual: return "Verified visual"
        }
    }
    private func name(_ kind: InteractionEventKind) -> String {
        switch kind {
        case .actionReserved: return "Step reserved (not dispatched)"
        case .actionDispatched: return "Step dispatched"
        case .verifiedApplied: return "Verified result"
        case .verifiedNoEffect: return "Verified no effect"
        case .unknownEffect: return "Outcome unknown"
        case .userPaused: return "User takeover"
        case .steeringRequested: return "Instruction requested"
        case .drainRequired: return "Waiting for current step"
        case .resumeApproved: return "Resume approved"
        case .steeringDelivered: return "Same-task instruction acknowledged"
        case .stopRequested: return "Stop requested"
        case .stopped: return "Local task closed"
        case .completed: return "Verified terminal"
        case .uncertaintyReconciled: return "Unknown result reconciled; old task closed"
        }
    }

    var body: some View {
        VStack(alignment:.leading, spacing:12) {
            HStack {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if let resume, status == .pausedByUser || status == .pausedForSteering {
                    Button("Review Resume", action:resume)
                }
                if let stop, [.ready,.executing,.draining,.pausedByUser,.pausedForSteering,.stopRequested].contains(status) {
                    Button("Stop", action:stop).disabled(status == .stopRequested)
                }
            }
            if events.isEmpty {
                Text("No observed steps yet.").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment:.leading,spacing:9) {
                        ForEach(Array(events.enumerated()), id:\.offset) { _, item in
                            HStack(alignment:.firstTextBaseline) {
                                Text(item.timestamp, style:.time).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                Text(name(item.kind))
                                Spacer()
                                if let route = item.route { Text(routeName(route)).font(.caption).foregroundStyle(.secondary) }
                            }
                            .accessibilityElement(children:.combine)
                        }
                    }
                }
                .frame(maxHeight:240)
            }
        }.padding(12)
    }
}

struct ScopedContextPreviewView: View {
    let attachments: [ScopedAttachment]
    // Host provides an exact source label derived from explicit selection;
    // labels are display-only, never route authority.
    let sourceLabel: (ContextSource) -> String
    let authorizedRecipientLabel: String?
    var remove: ((UUID) -> Void)?
    var reviewRelease: (() -> Void)?

    private var allPreviewsAvailable: Bool {
        attachments.allSatisfy { attachment in
            if case let .image(data) = attachment.payload { return NSImage(data:data) != nil }
            return true
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            Text("Review selected context").font(.headline).accessibilityAddTraits(.isHeader)
            Text("Only the items shown here are eligible to share. Check redactions and recipient before continuing.")
                .font(.callout).foregroundStyle(.secondary)
            if attachments.isEmpty { Text("No context selected.").foregroundStyle(.secondary) }
            ScrollView {
                VStack(alignment:.leading, spacing:12) {
                    ForEach(attachments,id:\.id) { attachment in
                        VStack(alignment:.leading,spacing:6) {
                            HStack {
                                Text(sourceLabel(attachment.source)).font(.subheadline.weight(.semibold))
                                Spacer()
                                if let remove { Button("Remove") { remove(attachment.id) } }
                            }
                            switch attachment.payload {
                            case let .text(value):
                                Text(value).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
                            case let .image(data):
                                if let image = NSImage(data:data) {
                                    Image(nsImage:image).resizable().scaledToFit().accessibilityLabel("Selected and redacted image preview")
                                } else { Text("Image preview unavailable").foregroundStyle(.secondary) }
                            }
                        }
                        .padding(8).background(.quaternary,in:RoundedRectangle(cornerRadius:8))
                    }
                }
            }.frame(maxHeight:320)
            if let authorizedRecipientLabel {
                Text("Recipient: \(authorizedRecipientLabel)").font(.callout)
                if let reviewRelease {
                    Button("Review Release",action:reviewRelease).disabled(attachments.isEmpty || !allPreviewsAvailable)
                }
            } else { Text("No authorized recipient. Nothing can be shared.").foregroundStyle(.secondary) }
        }.padding(12)
    }
}

struct WorkflowRecipePreviewView: View {
    let recipe: WorkflowRecipe
    var review: (() -> Void)?
    private func label(_ step: WorkflowActionKind) -> String {
        switch step {
        case .inspect: return "Inspect"
        case .navigate: return "Navigate"
        case .prefillDraft: return "Prepare draft"
        case .editDocument: return "Edit document"
        case .authorizedTool: return "Use an approved tool"
        }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            Text(recipe.name).font(.headline).accessibilityAddTraits(.isHeader)
            Text("These are reusable step templates, not saved permissions. Every run needs fresh selections and review.")
                .font(.callout).foregroundStyle(.secondary)
            ForEach(Array(recipe.steps.enumerated()),id:\.element.id) { index,step in
                VStack(alignment:.leading,spacing:4) {
                    Text("\(index + 1). \(label(step.action))").font(.subheadline.weight(.medium))
                    Text("\(step.appBundleID) · \(step.route.rawValue)").font(.caption).foregroundStyle(.secondary)
                    if !step.inputSlots.isEmpty { Text("Inputs: \(step.inputSlots.joined(separator:", "))").font(.caption) }
                    if step.action.requiresEffectConsent { Text("Requires effect confirmation").font(.caption).foregroundStyle(.secondary) }
                }
            }
            if let review { Button("Review New Run",action:review) }
        }.padding(12)
    }
}
