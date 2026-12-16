import SwiftUI

/// First launch: permissions, a model, then something to try.
struct WelcomeView: View {
  @ObservedObject var app: AppModel
  @State private var step = 0
  private let practice = [
    ("pencil.and.outline", "Circle the clock in the menu bar and label it"),
    ("app.badge", "Open Calculator and work out 18% of 240"),
    ("note.text", "Open TextEdit and write a three line packing list"),
    ("questionmark.bubble", "What’s on my screen right now?"),
  ]

  var body: some View {
    VStack(spacing: 0) {
      VStack(spacing: 10) {
        Bloom(isThinking: step == 2, size: 84, motion: app.preferences.motion).padding(.top, 34)
        Text(["Let OpenDive see and use your Mac", "Choose a model", "Try it"][step]).font(.title.weight(.semibold))
        Text([
          "macOS asks you to allow each of these once.",
          "It sees pictures of your screen while it works for you.",
          "Press \(app.preferences.showShortcut.text) at any time, then type or talk. Press Escape twice to stop.",
        ][step]).foregroundStyle(.secondary).multilineTextAlignment(.center)
      }.padding(.horizontal, 40)
      Form {
        switch step {
        case 0: PermissionSection(app: app)
        case 1:
          Section {
            ForEach(app.preferences.connections) { connection in
              Button { app.select(connection.id) } label: {
                HStack {
                  Image(systemName: app.preferences.connection?.id == connection.id ? "largecircle.fill.circle" : "circle")
                  Text(connection.name)
                  Spacer()
                  Text(connection.kind == .local ? "Stays on this Mac" : connection.kind == .codex ? "ChatGPT plan" : URL(string: connection.url)?.host() ?? "")
                    .foregroundStyle(.secondary)
                }.contentShape(Rectangle())
              }.buttonStyle(.plain)
            }
            if app.preferences.connections.isEmpty { Text("No models were found on this Mac.") }
            Button("Set Up Another…") { app.windows.showSettings(app, page: .models) }
          }
        default:
          Section {
            ForEach(practice, id: \.1) { icon, text in
              Button {
                finish()
                app.show(voice: false)
                app.submit(text)
              } label: { Label(text, systemImage: icon).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }
              .buttonStyle(.plain).padding(.vertical, 3)
            }
            Button("Open a window to practise on") {
              finish()
              app.windows.showPractice(app)
            }
          }
        }
      }.formStyle(.grouped).scrollDisabled(step == 2)
      HStack {
        if step > 0 { Button("Back") { step -= 1 } }
        Spacer()
        if step == 0, app.missing.any { Text("You can finish this later.").font(.callout).foregroundStyle(.secondary) }
        Button(step == 2 ? "Done" : "Continue") {
          if step == 2 {
            finish()
            app.show(voice: false)
          } else {
            step += 1
          }
        }.keyboardShortcut(.defaultAction).buttonStyle(.glassProminent).controlSize(.large)
      }.padding(20)
    }
  }
  private func finish() {
    app.preferences.finishedSetup = true
    app.windows.closeWelcome()
  }
}
