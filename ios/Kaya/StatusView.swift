import SwiftUI

/// The single screen: status first, settings below (docs/11 §7).
struct StatusView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        NavigationStack {
            Form {
                if model.expiryWarning {
                    Section {
                        Label("The signing profile expires in \(max(model.daysUntilExpiry, 0)) day(s). Rebuild from Xcode.",
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
                if let message = model.message { Section { Text(message) } }
                if model.backfillOwed > 0 {
                    Section {
                        Label("Backfill incomplete: \(model.backfillOwed) window(s) of hourly data still owed. Tap the backfill button to retry them.",
                              systemImage: "clock.arrow.circlepath")
                            .foregroundStyle(.orange)
                    }
                }

                Section("Sync status") {
                    if model.summary.isEmpty { Text("Nothing synced yet").foregroundStyle(.secondary) }
                    ForEach(model.summary) { row in
                        VStack(alignment: .leading) {
                            Text(row.id).font(.headline)
                            Text(row.lastSuccess.map { "Last success \($0.formatted(.relative(presentation: .named)))" } ?? "Never synced")
                            Text("\(row.sentToday) items sent today").foregroundStyle(.secondary)
                            if let error = row.error { Text("Last error: \(error)").foregroundStyle(.red) }
                            if let retryAt = row.retryAt {
                                Text("Waiting to retry until \(retryAt.formatted(date: .omitted, time: .shortened)); Sync now skips the wait")
                                    .foregroundStyle(.orange)
                            }
                            if row.rejected > 0 {
                                Text("\(row.rejected) rows rejected by the server (invalid; skipped). Reset anchors re-reads everything.")
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                    LabeledContent("Background delivery",
                                   value: model.backgroundDelivery.map { $0 ? "enabled" : "not available" } ?? "unknown")
                }

                Section("What the app can see in Health") {
                    ForEach(model.visibility) { v in
                        LabeledContent(v.id, value: v.count == 0 ? "none visible" : "from \(v.earliest?.formatted(date: .abbreviated, time: .omitted) ?? "?")")
                    }
                    Text("\"None visible\" means no data or no permission: iOS hides which. Check Settings → Health → Data Access.")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section("Server") {
                    TextField("https://your-ingest.vercel.app", text: $model.serverURL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    SecureField(model.tokenSaved ? "Token saved (enter to replace)" : "Ingest token", text: $model.tokenDraft)
                    Button("Save token", action: model.saveToken).disabled(model.tokenDraft.isEmpty)
                }

                Section {
                    Button("Sync now") { Task { await model.sync() } }
                    Button(model.backfillOwed > 0 ? "Retry \(model.backfillOwed) failed backfill window(s)" : "Backfill 90 days") { Task { await model.backfill() } }
                    Button("Reset anchors", role: .destructive, action: model.resetAnchors)
                }.disabled(model.busy)
            }
            .navigationTitle("Kaya")
            .overlay { if model.busy { ProgressView() } }
            .refreshable { await model.loadVisibility() }
        }
    }
}
