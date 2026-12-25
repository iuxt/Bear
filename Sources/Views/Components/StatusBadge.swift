import SwiftUI
import TaskTickCore

extension ExecutionStatus {
    /// Semantic colour for this status, shared by every place that renders
    /// execution state (StatusBadge, sidebar row indicator, …).
    var color: Color {
        switch self {
        case .running: .blue
        case .success: .green
        case .failure: .red
        case .timeout: .orange
        case .cancelled: .gray
        }
    }
}

/// A small badge displaying execution status with color and icon.
struct StatusBadge: View {
    @Environment(\.backgroundProminence) private var backgroundProminence
    let status: ExecutionStatus
    var compact: Bool = false

    private var color: Color {
        backgroundProminence == .increased ? .primary : status.color
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: status.iconName)
                .font(.caption2)
                .foregroundStyle(color)
                .scaleEffect(status.iconScale)
            if !compact {
                Text(status.displayName)
                    .font(.caption)
                    .fontWeight(.medium)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.displayName)
        .padding(.horizontal, compact ? 6 : 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.1), in: Capsule())
    }
}
