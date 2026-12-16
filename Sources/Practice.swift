import SwiftUI

/// Small things to try OpenDive on, where a mistake changes nothing.
struct Practice: Equatable {
  struct Job: Identifiable {
    let id: Int
    let icon: String
    let request: String
  }
  static let jobs = [
    Job(id: 0, icon: "fork.knife", request: "In the Practice window, fill in the expense: Blue Bottle, 24.50, in the Food category, then save it"),
    Job(id: 1, icon: "speaker.wave.2", request: "In the Practice window, set the podcast volume to about 70"),
    Job(id: 2, icon: "calendar", request: "In the Practice window, move Dentist from Tuesday to Friday"),
    Job(id: 3, icon: "checklist", request: "In the Practice window, add milk and eggs to the shopping list, and tick off bread"),
  ]
  static let categories = ["Choose…", "Travel", "Food", "Office"]
  static let days = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday"]
  struct Item: Equatable, Identifiable {
    var id: String { name }
    var name: String
    var isTicked = false
  }

  var place = ""
  var amount = ""
  var category = categories[0]
  var isSaved = false
  var volume = 20.0
  var dentist = "Tuesday"
  var list = [Item(name: "Bread"), Item(name: "Coffee")]

  mutating func add(_ text: String) {
    let name = text.trimmingCharacters(in: .whitespaces)
    guard !name.isEmpty, !list.contains(where: { $0.name.lowercased() == name.lowercased() }) else { return }
    list.append(Item(name: name))
  }
  func isDone(_ job: Int) -> Bool {
    switch job {
    case 0: isSaved && place.lowercased().contains("blue bottle") && Double(amount.filter { $0.isNumber || $0 == "." }) == 24.5 && category == "Food"
    case 1: (65...75).contains(volume)
    case 2: dentist == "Friday"
    default:
      ["milk", "eggs"].allSatisfy { want in list.contains { $0.name.lowercased().contains(want) } }
        && list.contains { $0.name == "Bread" && $0.isTicked }
    }
  }
}

struct PracticeView: View {
  @ObservedObject var app: AppModel
  @State private var practice = Practice()
  @State private var adding = ""

  var body: some View {
    Form {
      Section("Ask OpenDive to") {
        ForEach(Practice.jobs) { job in
          HStack {
            Image(systemName: practice.isDone(job.id) ? "checkmark.circle.fill" : job.icon)
              .foregroundStyle(practice.isDone(job.id) ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary)).frame(width: 22)
            Text(job.request.replacingOccurrences(of: "In the Practice window, ", with: "").capitalizedFirst)
            Spacer()
            Button("Try") {
              app.show(voice: false)
              app.submit(job.request)
            }
            .accessibilityLabel("Try job \(job.id + 1)")
            // Out of the way while it works, so a model doesn't press them itself.
            .opacity(app.session.state == .idle ? 1 : 0).accessibilityHidden(app.session.state != .idle).disabled(app.session.state != .idle)
          }
        }
      }
      Section("Expense") {
        TextField("Place", text: $practice.place)
        TextField("Amount", text: $practice.amount)
        Picker("Category", selection: $practice.category) { ForEach(Practice.categories, id: \.self) { Text($0) } }
        HStack {
          if practice.isSaved { Text("Saved").foregroundStyle(.green) }
          Spacer()
          Button("Save Expense") { practice.isSaved = true }.disabled(practice.place.isEmpty || practice.amount.isEmpty)
        }
      }
      Section("Podcast") {
        Slider(value: $practice.volume, in: 0...100) { Text("Volume") }
        LabeledContent("Now", value: "\(Int(practice.volume))")
      }
      Section("This week") {
        ForEach(Practice.days, id: \.self) { day in
          LabeledContent(day) { if practice.dentist == day { Text("Dentist 10:00") } }
        }
        Picker("Dentist is on", selection: $practice.dentist) { ForEach(Practice.days, id: \.self) { Text($0) } }
      }
      Section("Shopping list") {
        ForEach($practice.list) { $item in Toggle(item.name, isOn: $item.isTicked).toggleStyle(.checkbox) }
        HStack {
          TextField("New item", text: $adding).onSubmit(add)
          Button("Add Item", action: add).disabled(adding.isEmpty)
        }
      }
      Section { Button("Start Over") { (practice, adding) = (Practice(), "") } }
    }
    .formStyle(.grouped)
  }
  private func add() {
    practice.add(adding)
    adding = ""
  }
}

extension String {
  var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
  /// Web addresses become links. Only what's written out in full, so nobody is sent somewhere unseen.
  var withLinks: AttributedString {
    var text = AttributedString(self)
    let finder = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    for match in finder?.matches(in: self, range: NSRange(startIndex..., in: self)) ?? [] {
      guard let url = match.url, ["http", "https"].contains(url.scheme?.lowercased()), let range = Range(match.range, in: self),
        let place = Range(range, in: text)
      else { continue }
      text[place].link = url
      text[place].underlineStyle = .single
    }
    return text
  }
}
