import SwiftUI

/// Tasks, memory files and past conversations, as the model sees them.
struct NotesView: View {
  enum Item: Hashable {
    case file(String)
    case task(Int)
    case window(Int)
  }
  @ObservedObject var app: AppModel
  @State private var selection: Item?
  @State private var tasks: [WorkTask] = []
  @State private var files: [String] = []
  @State private var windows: [(id: Int, started: Date, items: Int)] = []
  @State private var text = ""
  @State private var saved = ""
  @State private var problem = ""

  var body: some View {
    NavigationSplitView {
      List(selection: $selection) {
        Section("Memory") {
          ForEach(Array(Set(files).union(WorkStore.pinnedFiles)).sorted(), id: \.self) { Label($0, systemImage: "doc.text").tag(Item.file($0)) }
        }
        ForEach([(TaskState.active, "Working on"), (.queued, "Waiting"), (.done, "Finished")], id: \.1) { state, title in
          let some = tasks.filter { $0.state == state }
          if !some.isEmpty {
            Section(title) {
              ForEach(some) { task in
                Label("\(task.id). \(task.title)", systemImage: icon(task)).tag(Item.task(task.id))
              }
            }
          }
        }
        Section("Conversations") {
          ForEach(windows, id: \.id) { window in
            Label(window.started.formatted(date: .abbreviated, time: .shortened), systemImage: "text.bubble").badge(window.items).tag(Item.window(window.id))
          }
        }
      }.navigationSplitViewColumnWidth(240)
    } detail: {
      switch selection {
      case .file(let name):
        VStack(alignment: .leading) {
          TextEditor(text: $text).font(.body.monospaced())
          HStack {
            Text(problem).foregroundStyle(.red)
            Spacer()
            Button("Save") { save(name) }.disabled(text == saved).keyboardShortcut("s")
          }.padding(10)
        }.navigationTitle(name)
      case .task(let id):
        if let task = tasks.first(where: { $0.id == id }) {
          Form {
            LabeledContent("State", value: task.state.rawValue.capitalized + (task.reason.map { ", \($0.rawValue)" } ?? ""))
            LabeledContent("Started", value: task.created.formatted())
            Button("Carry On") { app.submit("Carry on with task \(id): \(task.title). Read its notes first if it has any.") }
              .disabled(task.state == .done)
            ForEach((try? app.store.listFiles("task\(id)")) ?? [], id: \.self) { name in
              Section(name) { Text((try? app.store.readFile(name)) ?? "").textSelection(.enabled) }
            }
          }.formStyle(.grouped).navigationTitle(task.title)
        }
      case .window(let id):
        List((try? app.store.history(HistoryQuery(window: id, limit: 200))) ?? []) { item in
          VStack(alignment: .leading) {
            Text("\(item.role.capitalized), \(item.time.formatted(date: .omitted, time: .standard))").font(.caption).foregroundStyle(.secondary)
            Text(item.text).textSelection(.enabled)
          }
        }.navigationTitle("Conversation \(id)")
      case nil: Text("Choose something on the left.").foregroundStyle(.secondary)
      }
    }
    .onChange(of: selection) { _, new in
      problem = ""
      if case .file(let name) = new {
        text = (try? app.store.readFile(name)) ?? ""
        saved = text
      }
    }
    .task {
      while !Task.isCancelled {
        tasks = (try? app.store.tasks(limit: 200)) ?? []
        files = (try? app.store.listFiles()) ?? []
        windows = (try? app.store.windows(limit: 50)) ?? []
        try? await Task.sleep(for: .seconds(2))
      }
    }
  }
  private func save(_ name: String) {
    do {
      try app.store.writeFile(name, text)
      (saved, problem) = (text, "")
    } catch { problem = error.localizedDescription }
  }
  private func icon(_ task: WorkTask) -> String {
    switch task.state {
    case .active: "play.circle"
    case .queued: "pause.circle"
    case .done: task.reason == .success ? "checkmark.circle" : "xmark.circle"
    }
  }
}
