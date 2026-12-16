import AppKit
import SwiftUI

struct LogView: View {
  @ObservedObject var app: AppModel
  @State private var entries: [Log.Entry] = []
  @State private var hidden: Set<Log.Kind> = []
  @State private var search = ""
  @State private var follows = true
  @State private var pinned = false
  private var shown: [Log.Entry] {
    entries.filter { !hidden.contains($0.kind) && (search.isEmpty || $0.text.localizedCaseInsensitiveContains(search)) }
  }

  var body: some View {
    VStack(spacing: 0) {
      LogNumbers(session: app.session)
      Divider()
      ScrollViewReader { scroll in
        List(shown) { entry in
          VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
              Text(entry.kind.rawValue).foregroundStyle(tint(entry.kind)).fontWeight(.semibold)
              Text("#\(entry.request)")
              Text(entry.time, format: .dateTime.hour().minute().second().secondFraction(.fractional(2)))
            }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Text(entry.text).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
              .lineLimit(entry.kind == .request || entry.kind == .thinking ? 6 : nil)
          }.padding(.vertical, 2).id(entry.id)
        }
        .onChange(of: shown.last?.id) { _, last in if follows, let last { scroll.scrollTo(last, anchor: .bottom) } }
      }
      if entries.isEmpty { Text("Nothing has happened yet.").foregroundStyle(.secondary).padding() }
    }
    .searchable(text: $search)
    .toolbar {
      ToolbarItemGroup {
        Menu("Show", systemImage: "line.3.horizontal.decrease") {
          ForEach(Log.Kind.allCases, id: \.self) { kind in
            Toggle(kind.rawValue.capitalized, isOn: Binding { !hidden.contains(kind) } set: { if $0 { hidden.remove(kind) } else { hidden.insert(kind) } })
          }
        }
        Toggle("Follow", systemImage: "arrow.down.to.line", isOn: $follows)
        Menu("Copy", systemImage: "doc.on.doc") {
          Button("Last Request") { copy(Log.shared.lastRequest()) }
          Button("What’s Shown") { copy(shown.map(\.line).joined(separator: "\n")) }
          Button("Everything") { copy(Log.shared.everything()) }
        }
        Toggle("Keep on Top", systemImage: "pin", isOn: $pinned).onChange(of: pinned) { app.windows.pin("log", pinned) }
        Button("Show in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([Log.defaultFile]) }
        Button("Clear", systemImage: "trash") { Log.shared.clear() }
      }
    }
    .task {
      entries = Log.shared.all()
      for await _ in Log.shared.changes() {
        entries = Log.shared.all()
        try? await Task.sleep(for: .milliseconds(120))
      }
    }
  }
  private func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }
  private func tint(_ kind: Log.Kind) -> Color {
    switch kind {
    case .user, .voice: .blue
    case .model, .thinking: .purple
    case .action, .result: .green
    case .problem: .red
    case .safety: .orange
    case .request, .info: .secondary
    }
  }
}

private struct LogNumbers: View {
  @ObservedObject var session: Session
  var body: some View {
    HStack(spacing: 24) {
      number("Tokens in", session.used.input.formatted())
      number("Reused", session.used.cached.formatted())
      number("Tokens out", session.used.output.formatted())
      number("First words", String(format: "%.2f s", session.latency))
      number("Writing speed", String(format: "%.0f tokens/s", session.speed))
      number("Cost", session.cost.formatted(.currency(code: "USD").precision(.fractionLength(4))))
      Spacer()
    }.padding(12)
  }
  private func number(_ title: String, _ value: String) -> some View {
    VStack(alignment: .leading) {
      Text(title).font(.caption).foregroundStyle(.secondary)
      Text(value).monospacedDigit()
    }
  }
}
