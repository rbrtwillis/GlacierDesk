import SwiftUI

enum LegacyVaultRegions {
    static let all: [(code: String, name: String)] = [
        ("us-east-1", "US East (N. Virginia)"), ("us-east-2", "US East (Ohio)"), ("us-west-1", "US West (N. California)"),
        ("us-west-2", "US West (Oregon)"), ("af-south-1", "Africa (Cape Town)"), ("ap-east-1", "Asia Pacific (Hong Kong)"),
        ("ap-southeast-3", "Asia Pacific (Jakarta)"), ("ap-south-1", "Asia Pacific (Mumbai)"),
        ("ap-northeast-3", "Asia Pacific (Osaka)"), ("ap-northeast-2", "Asia Pacific (Seoul)"),
        ("ap-southeast-1", "Asia Pacific (Singapore)"), ("ap-southeast-2", "Asia Pacific (Sydney)"),
        ("ap-northeast-1", "Asia Pacific (Tokyo)"), ("ca-central-1", "Canada (Central)"),
        ("eu-central-1", "Europe (Frankfurt)"), ("eu-west-1", "Europe (Ireland)"), ("eu-west-2", "Europe (London)"),
        ("eu-south-1", "Europe (Milan)"), ("eu-west-3", "Europe (Paris)"), ("eu-north-1", "Europe (Stockholm)"),
        ("me-south-1", "Middle East (Bahrain)"), ("sa-east-1", "South America (São Paulo)"),
        ("us-gov-east-1", "AWS GovCloud (US-East)"), ("us-gov-west-1", "AWS GovCloud (US-West)")
    ]
}

/// Reusable disclosure container for resource groups in the storage sidebar.
struct StorageSidebarSection<Content: View>: View {
    let title: String
    let symbol: String
    let summary: String
    @Binding var isExpanded: Bool
    var isBusy = false
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: symbol)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(GlacierTheme.accent)
                        .frame(width: 30, height: 30)
                        .background(GlacierTheme.accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title).font(.callout.weight(.semibold))
                        Text(summary).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if isBusy {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(isExpanded ? 0 : -90))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .contentShape(RoundedRectangle(cornerRadius: 10))
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

            if isExpanded { content }
        }
    }
}

/// A consistent selectable row for S3 buckets, Glacier vaults, and future storage resources.
struct StorageResourceRow: View {
    let title: String
    var subtitle: String? = nil
    let symbol: String
    var isSelected = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: symbol).foregroundStyle(GlacierTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    if let subtitle {
                        Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if isSelected {
                    Image(systemName: "checkmark").font(.caption2.weight(.semibold)).foregroundStyle(GlacierTheme.accent)
                }
            }
            .font(.callout)
            .padding(.vertical, 7)
            .padding(.horizontal, 8)
            .background(isSelected ? GlacierTheme.accent.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .help(title)
    }
}

struct SidebarNavigationRow: View {
    let title: String
    let symbol: String
    var isSelected = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol).frame(width: 18).foregroundStyle(isSelected ? GlacierTheme.accent : .secondary)
                Text(title).font(.callout.weight(isSelected ? .semibold : .regular))
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(isSelected ? GlacierTheme.accent.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }
}
