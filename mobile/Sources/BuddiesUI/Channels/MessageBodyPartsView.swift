import BuddiesWire
import SwiftUI

/// Renders a typed `MessageBody` (plain text markdown or ordered structured parts).
/// Plain `.text` bodies pass straight through to `MarkdownContentView` with zero extra wrapper.
public struct MessageBodyPartsView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination

    private let bodyValue: MessageBody
    private let collapsible: Bool
    private let resolveMediaURL: ((String) -> URL?)?
    private let onOpenImage: ((URL, String) -> Void)?
    private let buddyNames: [String: String]
    private let taskStatuses: [String: TaskStatus]
    private let taskStatusLookup: ((String) -> TaskStatus?)?

    public init(
        body: MessageBody,
        collapsible: Bool = false,
        resolveMediaURL: ((String) -> URL?)? = nil,
        onOpenImage: ((URL, String) -> Void)? = nil,
        buddyNames: [String: String] = [:],
        taskStatuses: [String: TaskStatus] = [:],
        taskStatusLookup: ((String) -> TaskStatus?)? = nil
    ) {
        self.bodyValue = body
        self.collapsible = collapsible
        self.resolveMediaURL = resolveMediaURL
        self.onOpenImage = onOpenImage
        self.buddyNames = buddyNames
        self.taskStatuses = taskStatuses
        self.taskStatusLookup = taskStatusLookup
    }

    public var body: some View {
        switch bodyValue {
        case .text(let text):
            MarkdownContentView(
                text,
                collapsible: collapsible,
                resolveMediaURL: resolveMediaURL,
                onOpenImage: onOpenImage,
                buddyNames: buddyNames,
                taskStatuses: taskStatuses,
                taskStatusLookup: taskStatusLookup
            )
        case .parts:
            let grouped = MessageBodyParser.groupParts(bodyValue)
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(grouped.enumerated()), id: \.offset) { _, part in
                    partView(part)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func partView(_ part: GroupedMessageBodyPart) -> some View {
        switch part {
        case .text(let text):
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                MarkdownContentView(
                    text,
                    collapsible: collapsible,
                    resolveMediaURL: resolveMediaURL,
                    onOpenImage: onOpenImage,
                    buddyNames: buddyNames,
                    taskStatuses: taskStatuses,
                    taskStatusLookup: taskStatusLookup
                )
            }

        case .toolCalls(let calls, let workers):
            CollapsibleToolCallsView(calls: calls, workers: workers)

        case .tool(let call):
            ToolCallRowView(call: call)

        case .question(let question):
            MessageQuestionCardView(question: question)

        case .buddyBuilderResult(let event):
            BuddyBuilderResultCardView(event: event)

        case .buddyWorkerThread(let thread):
            WorkerThreadLaunchBadge(thread: thread)

        case .expedition(let id):
            PostExpeditionEvidenceCard(expeditionId: id)

        case .swarmLaunch(let command):
            SwarmLaunchBadgeView(command: command)

        case .unknown(let kind):
            UnknownMessagePartCard(kind: kind)
        }
    }
}

// MARK: - Collapsible Tool Calls

private struct CollapsibleToolCallsView: View {
    @Environment(\.buddiesTheme) private var theme

    let calls: [ToolCallPartSummary]
    let workers: [BuddyWorkerThread]

    @State private var isExpanded = false

    private var summaryLabel: String {
        if !calls.isEmpty {
            return "\(calls.count) tool \(calls.count == 1 ? "call" : "calls")"
        }
        return workers.count == 1 ? "Work launched" : "\(workers.count) workers launched"
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            Button {
                Haptics.selection()
                withAnimation(.easeInOut(duration: 0.18)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(theme.textMuted)
                        .frame(width: 12)

                    Image(systemName: calls.isEmpty ? "arrow.triangle.branch" : "wrench.and.screwdriver")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.textSecondary)

                    Text(summaryLabel)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(theme.textSecondary)

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(summaryLabel), \(isExpanded ? "expanded" : "collapsed")")

            if isExpanded {
                Rectangle()
                    .fill(theme.borderSubtle)
                    .frame(height: 0.75)

                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(calls.enumerated()), id: \.offset) { _, call in
                        ToolCallRowView(call: call)
                    }
                    ForEach(Array(workers.enumerated()), id: \.offset) { _, worker in
                        WorkerThreadLaunchBadge(thread: worker)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
        }
        .background(theme.elevSurface1.opacity(0.75), in: shape)
        .overlay {
            shape
                .strokeBorder(theme.borderSubtle, lineWidth: 1)
                .allowsHitTesting(false)
        }
    }
}

private struct ToolCallRowView: View {
    @Environment(\.buddiesTheme) private var theme

    let call: ToolCallPartSummary

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Text("·")
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundStyle(theme.textMuted)

            Text(call.formattedSummary)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(theme.textSecondary)
                .lineLimit(3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

            if call.isNonTerminalWarningStatus, let status = call.status {
                Text(status)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(status.lowercased() == "error" || status.lowercased() == "failed" ? theme.danger : theme.warning)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(theme.elevSurface2, in: Capsule())
            }
        }
    }
}

// MARK: - Question Card (mirrors AskUserQuestion.tsx)

private struct MessageQuestionCardView: View {
    @Environment(\.buddiesTheme) private var theme

    let question: AskUserQuestion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(question.questions.enumerated()), id: \.offset) { _, item in
                SingleQuestionCard(item: item)
            }
        }
    }
}

private struct SingleQuestionCard: View {
    @Environment(\.buddiesTheme) private var theme

    let item: AskUserQuestionItem
    @State private var selectedIndices: Set<Int> = []

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "questionmark.bubble.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.aiBright)

                Text((item.header?.isEmpty == false ? item.header! : "Question").uppercased())
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(theme.aiBright)

                if item.multiSelect == true {
                    Text("Multi-select")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(theme.textMuted)
                }

                Spacer(minLength: 0)
            }

            Text(item.question)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(theme.textEmphasis)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            if !item.options.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(item.options.enumerated()), id: \.offset) { idx, option in
                        let isSelected = selectedIndices.contains(idx)
                        let optionShape = RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous)
                        Button {
                            Haptics.selection()
                            toggle(idx)
                        } label: {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: optionIcon(isSelected: isSelected))
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(isSelected ? theme.primary : theme.textMuted)
                                    .padding(.top, 1)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.label)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(isSelected ? theme.textBright : theme.textEmphasis)
                                    if let description = option.description, !description.isEmpty {
                                        Text(description)
                                            .font(.caption2)
                                            .foregroundStyle(theme.textSecondary)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                isSelected ? theme.primarySoft : theme.elevSurface2,
                                in: optionShape
                            )
                            .overlay {
                                optionShape
                                    .strokeBorder(
                                        isSelected ? theme.primary.opacity(0.55) : theme.borderSubtle,
                                        lineWidth: 1
                                    )
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(BuddiesTheme.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.aiSoft.opacity(theme.isLight ? 0.34 : 0.22), in: shape)
        .overlay {
            shape
                .strokeBorder(theme.ai.opacity(0.30), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private func optionIcon(isSelected: Bool) -> String {
        if item.multiSelect == true {
            return isSelected ? "checkmark.square.fill" : "square"
        }
        return isSelected ? "largecircle.fill.circle" : "circle"
    }

    private func toggle(_ index: Int) {
        if item.multiSelect == true {
            if selectedIndices.contains(index) {
                selectedIndices.remove(index)
            } else {
                selectedIndices.insert(index)
            }
        } else {
            selectedIndices = [index]
        }
    }
}

// MARK: - Buddy Builder Result Card (mirrors BuddyBuilderResultCard.tsx)

private struct BuddyBuilderResultCardView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination

    let event: BuddyBuilderEvent
    @State private var showDetails = false

    var body: some View {
        switch event {
        case let .created(result):
            builderCard(
                badge: "Created",
                tint: theme.success,
                result: result,
                projects: result.projects ?? [],
                revision: nil
            )
        case let .updated(result, revision):
            builderCard(
                badge: "Updated",
                tint: theme.ai,
                result: result,
                projects: result.projects ?? [],
                revision: revision
            )
        case let .workCreated(result, project):
            builderCard(
                badge: "Work saved",
                tint: theme.primary,
                result: result,
                projects: [project],
                revision: nil
            )
        case let .unknown(action):
            HStack(spacing: 7) {
                Image(systemName: "sparkles")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.meta)
                Text("Buddy update: \(action)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(theme.textSecondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .buddiesElevation(.level1, cornerRadius: BuddiesTheme.Radius.sm, showBorder: true, borderColor: theme.borderSubtle)
        }
    }

    private func builderCard(
        badge: String,
        tint: Color,
        result: BuddyBuilderResult,
        projects: [BuddyBuilderProject],
        revision: Int?
    ) -> some View {
        let buddy = result.buddy
        let runtimeParts = [buddy.model ?? buddy.provider, buddy.reasoningEffort].compactMap { value -> String? in
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }
        let runtimeSummary = runtimeParts.isEmpty ? nil : runtimeParts.joined(separator: " · ")

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    Haptics.selection()
                    openDestination(.buddy(id: buddy.id))
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "person.crop.circle.fill")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(tint)

                        Text(buddy.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(theme.textBright)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens Buddy profile")

                Text(badge)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(tint.opacity(0.14), in: Capsule())

                Spacer(minLength: 4)

                Button {
                    Haptics.selection()
                    withAnimation(.easeInOut(duration: 0.16)) {
                        showDetails.toggle()
                    }
                } label: {
                    Image(systemName: showDetails ? "info.circle.fill" : "info.circle")
                        .font(.system(size: 15))
                        .foregroundStyle(showDetails ? theme.primary : theme.textMuted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Details for \(buddy.name)")
            }

            if showDetails {
                VStack(alignment: .leading, spacing: 6) {
                    if !buddy.role.isEmpty {
                        Text(buddy.role)
                            .font(.caption)
                            .foregroundStyle(theme.textPrimary)
                    }
                    if let runtimeSummary {
                        Text(runtimeSummary)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(theme.textSecondary)
                    }
                    if let revision {
                        Text("Working brief saved · revision \(revision)")
                            .font(.caption2)
                            .foregroundStyle(theme.textMuted)
                    }
                    if !projects.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("SAVED WORK")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(theme.textMuted)
                            ForEach(projects) { project in
                                HStack(spacing: 6) {
                                    Text(project.title)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(theme.textEmphasis)
                                        .lineLimit(1)
                                    Text(project.status)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(theme.textSecondary)
                                }
                            }
                        }
                    }
                    if !result.followUpQuestions.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("QUESTIONS TO SHARPEN")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(theme.textMuted)
                            ForEach(Array(result.followUpQuestions.enumerated()), id: \.offset) { _, question in
                                Text("• \(question)")
                                    .font(.caption2)
                                    .foregroundStyle(theme.textSecondary)
                            }
                        }
                    }
                }
                .padding(.top, 2)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .buddiesElevation(
            .level1,
            cornerRadius: BuddiesTheme.Radius.md,
            showBorder: true,
            borderColor: tint.opacity(0.32)
        )
    }
}

// MARK: - Worker Thread, Swarm Launch & Unknown Badges

private struct WorkerThreadLaunchBadge: View {
    @Environment(\.buddiesTheme) private var theme

    let thread: BuddyWorkerThread

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.branch")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(theme.primary)
            Text(thread.label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(theme.textEmphasis)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(theme.elevSurface2, in: Capsule())
        .overlay {
            Capsule().strokeBorder(theme.borderSubtle, lineWidth: 1)
        }
    }
}

private struct SwarmLaunchBadgeView: View {
    @Environment(\.buddiesTheme) private var theme

    let command: String

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "square.grid.2x2.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(theme.meta)
            Text("Swarm")
                .font(.caption2.weight(.bold))
                .foregroundStyle(theme.meta)
            Text(command)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(theme.textPrimary)
                .lineLimit(2)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous)
                .strokeBorder(theme.meta.opacity(0.30), lineWidth: 1)
        }
    }
}

private struct UnknownMessagePartCard: View {
    @Environment(\.buddiesTheme) private var theme

    let kind: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "puzzlepiece.extension")
                .font(.caption2)
                .foregroundStyle(theme.textMuted)
            Text("Unsupported message part (\(kind))")
                .font(.caption)
                .foregroundStyle(theme.textMuted)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(theme.elevSurface1.opacity(0.6), in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.xs, style: .continuous))
    }
}
