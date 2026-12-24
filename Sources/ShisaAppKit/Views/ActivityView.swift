import ShisaClient
import SwiftUI

struct ActivityView: View {
    let core: AppCore

    var body: some View {
        @Bindable var activity = core.activity
        VStack(spacing: 0) {
            HStack {
                Picker("Result", selection: $activity.result) {
                    Text("All results").tag(AuditResult?.none)
                    Divider()
                    ForEach(AuditResult.allCases, id: \.self) { Text($0.rawValue.capitalized).tag(AuditResult?.some($0)) }
                }
                .fixedSize()
                Spacer()
            }
            .padding(12)
            Divider()
            table
        }
        .task(id: activity.filter) {
            if !activity.search.isEmpty { try? await Task.sleep(for: .milliseconds(200)) }
            guard !Task.isCancelled else { return }
            await activity.load()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                await activity.follow()
            }
        }
    }

    private var table: some View {
        Table(core.activity.rows) {
            TableColumn("Time") { row in
                Text(row.entry.time.map { ClockText.entry($0) } ?? "").monospacedDigit()
            }
            .width(min: 110, ideal: 130)
            TableColumn("Event") { row in
                ActivityEventLabel(row: row)
            }
            .width(min: 100, ideal: 140)
            TableColumn("File") { row in Text(row.entry.file ?? "").truncationMode(.middle).help(row.entry.file ?? "") }
                .width(min: 120, ideal: 200)
            TableColumn("Details") { row in Text(row.entry.details).foregroundStyle(.secondary).help(row.entry.line) }
        }
        .lineLimit(1)
        .overlay {
            if core.activity.rows.isEmpty && !core.activity.isLoading {
                ContentUnavailableView("No entries", systemImage: "list.bullet.rectangle", description: Text("The audit log has no entry for this filter."))
            }
        }
    }
}

struct ActivityEventLabel: View {
    let row: ActivityRow

    var body: some View {
        let result = row.entry.result
        HStack(spacing: 5) {
            if let symbol = row.symbol ?? result?.symbol {
                Image(systemName: symbol)
                    .foregroundStyle(result?.color ?? Color.secondary)
                    .frame(width: 18)
                    .accessibilityLabel(result?.rawValue ?? "")
                    .accessibilityHidden(result == nil)
            }
            Text(row.event)
        }
    }
}

extension AuditResult {
    var symbol: String {
        switch self {
        case .approved: "checkmark.circle.fill"
        case .refused: "hand.raised.fill"
        case .failed: "xmark.octagon.fill"
        }
    }

    var color: Color {
        switch self {
        case .approved: .green
        case .refused: .orange
        case .failed: .red
        }
    }
}
