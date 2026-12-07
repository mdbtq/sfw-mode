import SwiftUI
import AppKit
import ServiceManagement

struct Policy: Codable, Equatable {
    var mode = "auto"
    var domains: [String] = []
    var days = [1, 2, 3, 4, 5]
    var start = "08:00"
    var end = "17:30"
    var scheduleEnabled = true
    var networks: [String] = []
    enum CodingKeys: String, CodingKey {
        case mode, domains, days, start, end, networks
        case scheduleEnabled = "schedule_enabled"
    }
}

struct ServiceStatus: Codable {
    let updated: Double
    let active: [String]
    let reason: String
    let network: String?
    let errors: [String]
    var fresh: Bool { Date().timeIntervalSince1970 - updated < 20 }
}

@MainActor
final class Model: ObservableObject {
    private let base = URL(fileURLWithPath: "/Library/Application Support/SFW Mode")
    @Published var policy = Policy()
    @Published var domains = ""
    @Published var status: ServiceStatus?
    @Published var message = ""
    @Published var loginEnabled = false
    @Published var installed = false
    private var timer: Timer?

    init() {
        load()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func load() {
        let path = base.appendingPathComponent("config/policy.json")
        do {
            policy = try JSONDecoder().decode(Policy.self, from: Data(contentsOf: path))
            domains = policy.domains.joined(separator: "\n")
            installed = true
        } catch {
            installed = false
            message = "Service or policy unavailable. Run install.sh first."
        }
    }

    func refresh() {
        let path = base.appendingPathComponent("status.json")
        status = try? JSONDecoder().decode(ServiceStatus.self, from: Data(contentsOf: path))
        loginEnabled = SMAppService.mainApp.status == .enabled
    }

    var icon: String {
        guard let status, status.fresh, status.errors.isEmpty else {
            return "exclamationmark.shield"
        }
        return status.active.isEmpty ? "shield" : "shield.lefthalf.filled"
    }

    private func matches(_ value: String, _ expression: String) -> Bool {
        value.range(of: expression, options: .regularExpression) != nil
    }

    func save() {
        guard installed else { message = "Install the service first."; return }
        var candidate = policy
        let values = domains.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
            .map { $0.hasPrefix("*.") ? String($0.dropFirst(2)) : $0 }
            .map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }
        let pattern = #"^(?=.{1,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$"#
        guard values.count <= 200, values.allSatisfy({
            matches($0, pattern) && !$0.hasSuffix(".local") && !$0.hasSuffix(".localhost")
        }) else { message = "Enter up to 200 valid domain names, one per line. No URLs or .local names."; return }
        guard matches(candidate.start, #"^(?:[01][0-9]|2[0-3]):[0-5][0-9]$"#),
              matches(candidate.end, #"^(?:[01][0-9]|2[0-3]):[0-5][0-9]$"#),
              !candidate.scheduleEnabled || candidate.start != candidate.end else {
            message = "Use HH:mm and different start/end times."
            return
        }
        candidate.domains = Array(Set(values)).sorted()
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(candidate).write(to: base.appendingPathComponent("config/policy.json"), options: .atomic)
            policy = candidate
            domains = candidate.domains.joined(separator: "\n")
            message = "Saved. The service will evaluate your policy shortly."
        } catch {
            message = "Could not save: \(error.localizedDescription)"
        }
    }

    func changeMode(_ mode: String) {
        // Mode changes must not silently save an unfinished edit.
        guard installed else { return }
        let path = base.appendingPathComponent("config/policy.json")
        do {
            var saved = try JSONDecoder().decode(Policy.self, from: Data(contentsOf: path))
            saved.mode = mode
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(saved).write(to: path, options: .atomic)
            policy.mode = mode
            message = "Mode saved. Waiting for the service."
        } catch {
            message = "Could not change mode: \(error.localizedDescription)"
        }
    }

    func addNetwork() {
        guard let status, status.fresh, let network = status.network else { return }
        if !policy.networks.contains(network) && policy.networks.count < 30 {
            policy.networks.append(network)
        }
    }

    func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            refresh()
        } catch {
            message = "Could not change login item: \(error.localizedDescription)"
        }
    }
}

struct Panel: View {
    @ObservedObject var model: Model
    private let weekdays = ["M", "T", "W", "T", "F", "S", "S"]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: model.icon)
                    .font(.system(size: 27))
                    .foregroundStyle(model.status?.fresh == true && model.status?.errors.isEmpty == true ? Color.accentColor : Color.orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text("SFW Mode").font(.headline)
                    if let status = model.status, status.fresh {
                        Text("\(status.active.count) scoped resolver(s) · \(status.reason)")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Background service unavailable").font(.caption).foregroundStyle(.orange)
                    }
                }
                Spacer()
            }
            if let status = model.status, status.fresh, !status.errors.isEmpty {
                ForEach(status.errors, id: \.self) { error in
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            Picker("Mode", selection: Binding(get: { model.policy.mode }, set: { model.changeMode($0) })) {
                Text("Automatic").tag("auto")
                Text("Always").tag("always")
                Text("Paused").tag("off")
            }.pickerStyle(.segmented).disabled(!model.installed)

            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Blocked domains").font(.subheadline.weight(.semibold))
                    TextEditor(text: $model.domains)
                        .font(.system(.body, design: .monospaced))
                        .frame(height: 100)
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.secondary.opacity(0.25)))
                    Text("One domain per line. Includes all subdomains.")
                        .font(.caption).foregroundStyle(.secondary)

                    Toggle("Schedule", isOn: $model.policy.scheduleEnabled).font(.subheadline.weight(.semibold))
                    if model.policy.scheduleEnabled {
                        HStack(spacing: 4) {
                            ForEach(1...7, id: \.self) { day in
                                let selected = model.policy.days.contains(day)
                                Button {
                                    if selected { model.policy.days.removeAll { $0 == day } }
                                    else { model.policy.days.append(day); model.policy.days.sort() }
                                } label: {
                                    Text(weekdays[day - 1]).frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .tint(selected ? .accentColor : .secondary)
                                .background(selected ? Color.accentColor.opacity(0.15) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                                .accessibilityLabel(Calendar.current.weekdaySymbols[(day % 7)])
                                .accessibilityAddTraits(selected ? .isSelected : [])
                            }
                        }
                        HStack {
                            TextField("Start", text: $model.policy.start).frame(width: 80)
                            Text("to").foregroundStyle(.secondary)
                            TextField("End", text: $model.policy.end).frame(width: 80)
                            Spacer()
                            Text("24-hour time").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Divider()
                    Text("Networks").font(.subheadline.weight(.semibold))
                    Text("Current: " + (model.status?.fresh == true ? (model.status?.network ?? "Unknown") : "Unknown"))
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                    ForEach(model.policy.networks, id: \.self) { network in
                        HStack {
                            Text(network).font(.caption.monospaced())
                            Spacer()
                            Button(role: .destructive) {
                                model.policy.networks.removeAll { $0 == network }
                            } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                            .accessibilityLabel("Remove network")
                        }
                    }
                    Button("Add Current Network", action: model.addNetwork)
                        .disabled(model.status?.fresh != true || model.status?.network == nil)
                    Text("Automatic mode blocks when the schedule OR a saved gateway matches.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.trailing, 2)
                .disabled(!model.installed)
            }
            // A MenuBarExtra window sizes to its content, and a ScrollView with only a
            // maximum height collapses to zero there; give it a fixed height instead.
            .frame(height: 420)
            HStack {
                Button("Reload", action: model.load)
                Spacer()
                Button("Save Policy", action: model.save).buttonStyle(.borderedProminent).disabled(!model.installed)
            }
            if !model.message.isEmpty {
                Text(model.message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Toggle("Open at Login", isOn: Binding(get: { model.loginEnabled }, set: { model.setLogin($0) }))
                    .toggleStyle(.checkbox)
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }.font(.caption)
            Text("DNS-only. Quitting the menu bar does not pause blocking.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 350)
    }
}

@main
@MainActor
struct SFWModeApp: App {
    @StateObject private var model = Model()
    var body: some Scene {
        MenuBarExtra("SFW Mode", systemImage: model.icon) {
            Panel(model: model)
        }.menuBarExtraStyle(.window)
    }
}
