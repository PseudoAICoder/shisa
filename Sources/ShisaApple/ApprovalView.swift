import AppKit
import LocalAuthentication
import LocalAuthenticationEmbeddedUI
import ShisaCore
import ShisaDial
import SwiftUI

struct ApprovalView: View {
    private static let iconSize: CGFloat = 44
    private static let shisaIcon = Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
        .flatMap { NSImage(contentsOf: $0) }

    @Environment(\.appearsActive) private var appearsActive

    let presentation: ApprovalPresentation
    let countdown: PromptCountdown?
    let context: LAContext?
    let fallback: () -> Void
    let cancel: () -> Void
    let changeSeconds: (Int) -> Void
    @State var selection: Int? = nil
    @State private var dials = SettingsDialGroup()

    private func select(_ seconds: Int) {
        selection = seconds
        changeSeconds(seconds)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                if let icon = Self.shisaIcon {
                    Image(nsImage: icon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: Self.iconSize, height: Self.iconSize)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("Shisa").foregroundStyle(.secondary).font(.subheadline)
                    Text(verbatim: presentation.title).font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                }
                if let countdown, countdown.timeout > 0 {
                    Spacer(minLength: 0)
                    CountdownRing(countdown: countdown)
                }
            }
            Text(verbatim: presentation.detail).fixedSize(horizontal: false, vertical: true)
            if !presentation.sections.isEmpty {
                VStack(spacing: 0) {
                    let limits = ApprovalListLayout.visibleRows(for: presentation.sections.map { $0.rows.count })
                    ForEach(presentation.sections.indices, id: \.self) { index in
                        ApprovalSection(section: presentation.sections[index], visibleRows: limits[index])
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .background(.background, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(.separator))
            }
            if let initial = presentation.accessSeconds {
                let seconds = selection ?? initial
                HStack(spacing: 12) {
                    Text("Access time").fontWeight(.medium)
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(SettingsDial.Unit.seconds.description(seconds))
                        Text(PromptText.timeBreakdown(seconds: seconds))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .monospacedDigit()
                    SettingsDial(title: "Access time", unit: .seconds, value: seconds,
                                 defaultValue: initial, savedValue: nil,
                                 maximum: presentation.maximumSeconds, group: dials) { value in
                        select(value)
                    }
                    .frame(width: 120, height: 28)
                    .help("Drag left or right to change the time for this approval only.")
                }
            }
            if let warning = presentation.warning {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if presentation.destructive {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .accessibilityHidden(true)
                    }
                    Text(verbatim: warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(presentation.destructive ? Color.red : Color.primary)
            }
            Divider()
            HStack(spacing: 10) {
                if let context {
                    AuthenticationIcon(context: context)
                        .saturation(appearsActive ? 1 : 0)
                        .frame(width: Self.iconSize, height: Self.iconSize)
                        .background(.white, in: Circle().inset(by: 3))
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Authenticate to approve").fontWeight(.medium)
                        Button("Use System Dialog…", action: fallback).buttonStyle(.link)
                    }
                } else {
                    Button("Continue with macOS…", action: fallback)
                }
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
        .frame(width: 468, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

enum ApprovalListLayout {
    private static let targetLines = 9
    private static let minimumRows = 2

    static func visibleRows(for counts: [Int]) -> [Int] {
        var limits = counts.map { min(minimumRows, $0) }
        var remaining = targetLines - counts.count - limits.reduce(0, +)
        while remaining > 0 {
            let expandable = counts.indices.filter { limits[$0] < counts[$0] }
            guard !expandable.isEmpty else { break }
            for index in expandable.prefix(remaining) {
                limits[index] += 1
                remaining -= 1
            }
        }
        return limits
    }
}

private struct ApprovalSection: View {
    let section: ApprovalPresentation.Section
    let visibleRows: Int
    @State private var hasMoreBelow = true
    @ScaledMetric private var rowHeight: CGFloat = 32

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(verbatim: section.title)
                Spacer(minLength: 8)
                    .overlay(alignment: .trailing) {
                        if section.rows.count > visibleRows && hasMoreBelow {
                            Label("Scroll to view more", systemImage: "chevron.down")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .allowsHitTesting(false)
                        }
                    }
                if section.rows.count > 1 {
                    Text(verbatim: String(section.rows.count)).foregroundStyle(.secondary)
                }
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(.quaternary.opacity(0.5))
            if section.rows.count > visibleRows {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) { rows }
                }
                .frame(height: CGFloat(visibleRows) * rowHeight)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.visibleRect.maxY < geometry.contentSize.height - 0.5
                } action: { _, moreBelow in
                    hasMoreBelow = moreBelow
                }
            } else {
                rows
            }
        }
    }

    @ViewBuilder
    private func rowLabel(_ value: String) -> some View {
        if let slash = value.lastIndex(of: "/") {
            HStack(spacing: 0) {
                Text(verbatim: String(value[...slash])).foregroundStyle(.secondary)
                Text(verbatim: String(value[value.index(after: slash)...])).bold()
            }
        } else {
            Text(verbatim: value)
        }
    }

    private var rows: some View {
        ForEach(section.rows.indices, id: \.self) { index in
            let value = section.rows[index]
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: value.hasPrefix("/") || value.hasPrefix("~/") ? "doc" : "tag")
                    .foregroundStyle(.secondary).accessibilityHidden(true)
                rowLabel(value).font(.system(.body, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: value))
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
            .help(Text(verbatim: value))
            .overlay(alignment: .bottom) {
                if index < section.rows.count - 1 { Divider().padding(.leading, 34) }
            }
        }
    }
}

private struct AuthenticationIcon: NSViewRepresentable {
    let context: LAContext

    func makeNSView(context: Context) -> LAAuthenticationView {
        let view = LAAuthenticationView(context: self.context, controlSize: .small)
        view.appearance = NSAppearance(named: .aqua)
        return view
    }

    func updateNSView(_ nsView: LAAuthenticationView, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: LAAuthenticationView, context: Context) -> CGSize? {
        nsView.fittingSize
    }
}

private struct CountdownRing: View {
    let countdown: PromptCountdown

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { _ in
            let remaining = countdown.remaining()
            let seconds = Int(remaining.rounded(.up))
            ZStack {
                Circle().stroke(.secondary.opacity(0.2), lineWidth: 3)
                Circle()
                    .trim(from: 0, to: remaining / countdown.timeout)
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text(String(seconds))
                    .font(.headline.monospacedDigit())
            }
            .frame(width: 36, height: 36)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Time left to answer")
            .accessibilityValue(Text(PromptText.duration(seconds: seconds)))
        }
        .help("Seconds before this prompt closes.")
    }
}
