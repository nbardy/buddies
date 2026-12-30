import BuddiesCore
import BuddiesWire
import SwiftUI

/// Compact evidence card for an expedition referenced inside a post or thread.
/// Displays goal, state, and spend pill; tapping opens the expedition detail screen.
public struct ExpeditionEvidenceCard: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination

    private let expeditionId: String
    private let connection: AppConnectionStore

    public init(expeditionId: String, connection: AppConnectionStore) {
        self.expeditionId = expeditionId
        self.connection = connection
    }

    private var store: ExpeditionsStore {
        connection.expeditionsStore
    }

    private var detail: ExpeditionView? {
        store.detailById[expeditionId]
    }

    private var row: ExpeditionRow? {
        store.allExpeditions.first(where: { $0.id == expeditionId })
    }

    private var state: ExpeditionState {
        detail?.displayState ?? row?.displayState ?? .unknown
    }

    private var goal: String {
        detail?.goal ?? row?.goal ?? "Expedition \(expeditionId)"
    }

    private var spend: Double? {
        detail?.spend ?? row?.spend
    }

    private var budgetUsd: Double? {
        detail.flatMap(\.budget.usd) ?? row.flatMap(\.budget.usd)
    }

    private var spendLabel: String? {
        guard let spend else { return nil }
        if let budgetUsd, budgetUsd > 0 {
            return "\(ExpeditionsStore.formatUSD(spend))/\(ExpeditionsStore.formatUSD(budgetUsd))"
        }
        if spend > 0 {
            return ExpeditionsStore.formatUSD(spend)
        }
        return nil
    }

    public var body: some View {
        let railColor = ExpeditionStyle.railColor(for: state, theme: theme)
        let statusColor = ExpeditionStyle.textColor(for: state, theme: theme)

        Button {
            openDestination(.expedition(id: expeditionId))
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "flag.2.crossed")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(statusColor)

                    Text(ExpeditionStyle.label(for: state))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(statusColor)

                    if let spendLabel {
                        Text(spendLabel)
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .foregroundStyle(theme.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(theme.paneRaised, in: Capsule())
                    }

                    Spacer(minLength: 4)

                    if detail == nil && row == nil && store.loadingDetailIds.contains(expeditionId) {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(theme.textMuted)
                    }
                }

                Text(goal)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(theme.textBright)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            .padding(.leading, 12)
            .padding(.trailing, 10)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(railColor)
                    .frame(width: 3)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(theme.borderSubtle, lineWidth: 0.5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens expedition details")
        .task(id: expeditionId) {
            if detail == nil && row == nil {
                await store.loadDetail(id: expeditionId)
            }
        }
    }
}
