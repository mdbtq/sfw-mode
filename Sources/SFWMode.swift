import SwiftUI
import AppKit
import ServiceManagement
import CoreLocation
import CoreWLAN

struct Policy: Codable, Equatable {
    var mode = "auto"
    var days = [1, 2, 3, 4, 5]
    var start = "08:00"
    var end = "17:30"
    var scheduleEnabled = true
    var networks: [String] = []
    /// Display names keyed by gateway fingerprint. Only the panel reads them; the daemon matches fingerprints.
    var networkNames: [String: String] = [:]
    enum CodingKeys: String, CodingKey {
        case mode, days, start, end, networks
        case scheduleEnabled = "schedule_enabled"
        case networkNames = "network_names"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        mode = try values.decode(String.self, forKey: .mode)
        days = try values.decode([Int].self, forKey: .days)
        start = try values.decode(String.self, forKey: .start)
        end = try values.decode(String.self, forKey: .end)
        scheduleEnabled = try values.decode(Bool.self, forKey: .scheduleEnabled)
        networks = try values.decode([String].self, forKey: .networks)
        // Policies saved before names existed have none.
        networkNames = try values.decodeIfPresent([String: String].self, forKey: .networkNames) ?? [:]
    }
}

struct ServiceStatus: Codable {
    let updated: Double
    let active: [String]
    let configured: Int?
    let reason: String
    let network: String?
    let errors: [String]
    var fresh: Bool { Date().timeIntervalSince1970 - updated < 20 }
}

@MainActor
final class Model: ObservableObject {
    private let base = URL(fileURLWithPath: "/Library/Application Support/SFW Mode")
    var domainsFile: URL { base.appendingPathComponent("config/domains.txt") }
    @Published var policy = Policy()
    @Published var status: ServiceStatus?
    @Published var message = ""
    @Published var loginEnabled = false
    @Published var installed = false
    /// The current Wi-Fi name; macOS only reveals it once the app has Location Services access.
    @Published var wifiName: String?
    private let location = CLLocationManager()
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
        wifiName = CWWiFiClient.shared().interface()?.ssid()
        // Name a network added before Location Services access was granted, once its Wi-Fi name is known.
        if let wifiName, let network = status?.network, policy.networks.contains(network),
           policy.networkNames[network, default: ""].isEmpty {
            policy.networkNames[network] = wifiName
        }
    }

    func name(of network: String) -> Binding<String> {
        Binding(get: { self.policy.networkNames[network, default: ""] },
                set: { self.policy.networkNames[network] = String($0.prefix(64)) })
    }

    var icon: String {
        guard let status, status.fresh, status.errors.isEmpty else {
            return "eye.trianglebadge.exclamationmark"
        }
        // The eye is shut while nothing is blocked and wide open while SFW Mode is watching.
        return status.active.isEmpty ? "eye.slash" : "eye.fill"
    }

    struct ModeAction {
        let mode: String
        let title: String
        let symbol: String
        let help: String
    }

    static let modeActions = [
        ModeAction(mode: "auto", title: "Follow Schedule", symbol: "calendar.badge.clock",
                   help: "Block during your schedule or on a saved network."),
        ModeAction(mode: "always", title: "Block Always", symbol: "eye.fill",
                   help: "Block now and keep blocking, regardless of schedule or network."),
        ModeAction(mode: "off", title: "Pause Blocking", symbol: "pause.fill",
                   help: "Stop blocking until you switch back."),
    ]

    /// The service reports the mode it applied in `reason`; until that matches the saved mode, a switch is pending.
    private var switching: Bool {
        guard let status else { return false }
        switch policy.mode {
        case "off": return status.reason != "Paused"
        case "always": return status.reason != "Always block"
        default: return status.reason == "Paused" || status.reason == "Always block"
        }
    }

    private var healthy: Bool {
        guard let status else { return false }
        return status.fresh && status.errors.isEmpty
    }

    var headline: String {
        guard let status, status.fresh else { return "Service unavailable" }
        if switching { return "Switching…" }
        return status.active.isEmpty ? "Not blocking" : "Blocking \(status.active.count) domain(s)"
    }

    var detail: String {
        guard let status, status.fresh else { return "Run install.sh, or wait for the service to start." }
        if switching { return "Waiting for the service to apply your change." }
        switch status.reason {
        case "Paused": return "Paused until you switch back."
        case "Always block": return "Always on, regardless of schedule or network."
        case "Schedule": return "Following your schedule: within working hours."
        case "Network": return "Following your schedule: on a saved network."
        case "Schedule + Network": return "Following your schedule: within working hours, on a saved network."
        case "Outside policy": return "Following your schedule: outside working hours, not on a saved network."
        default: return status.reason
        }
    }

    var stateColor: Color {
        guard healthy else { return .orange }
        return status?.active.isEmpty == false ? .accentColor : .secondary
    }

    private func matches(_ value: String, _ expression: String) -> Bool {
        value.range(of: expression, options: .regularExpression) != nil
    }

    func save() {
        guard installed else { message = "Install the service first."; return }
        let candidate = policy
        guard matches(candidate.start, #"^(?:[01][0-9]|2[0-3]):[0-5][0-9]$"#),
              matches(candidate.end, #"^(?:[01][0-9]|2[0-3]):[0-5][0-9]$"#),
              !candidate.scheduleEnabled || candidate.start != candidate.end else {
            message = "Use HH:mm and different start/end times."
            return
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(candidate).write(to: base.appendingPathComponent("config/policy.json"), options: .atomic)
            policy = candidate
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

    /// Open the domain list in the default text editor, creating it if it was removed.
    /// The daemon rereads the file every few seconds, so saving it in the editor is enough.
    func openDomains() {
        guard installed else { return }
        if !FileManager.default.fileExists(atPath: domainsFile.path) {
            let template = "# SFW Mode blocked domains\n# One domain per line; each includes all its subdomains. Text after # is ignored.\n"
            do {
                try Data(template.utf8).write(to: domainsFile, options: .withoutOverwriting)
            } catch {
                message = "Could not create domains.txt: \(error.localizedDescription)"
                return
            }
        }
        NSWorkspace.shared.open(domainsFile)
    }

    func addNetwork() {
        guard let status, status.fresh, let network = status.network else { return }
        if location.authorizationStatus == .notDetermined {
            location.requestWhenInUseAuthorization()
        }
        if !policy.networks.contains(network) && policy.networks.count < 30 {
            policy.networks.append(network)
            policy.networkNames[network] = wifiName ?? ""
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
                    .foregroundStyle(model.stateColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.headline).font(.headline)
                    Text(model.detail).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
            if let status = model.status, status.fresh, !status.errors.isEmpty {
                ForEach(status.errors, id: \.self) { error in
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            // Offer only the two modes you can switch to, named after what they do.
            HStack {
                ForEach(Model.modeActions.filter { $0.mode != model.policy.mode }, id: \.mode) { action in
                    Button { model.changeMode(action.mode) } label: {
                        Label(action.title, systemImage: action.symbol).frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                    .help(action.help)
                }
            }.disabled(!model.installed)

            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Blocked domains").font(.subheadline.weight(.semibold))
                            if let status = model.status, status.fresh, let count = status.configured {
                                Text("\(count) in domains.txt").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button("Edit Domains…", action: model.openDomains)
                            .help(model.domainsFile.path)
                    }
                    Text("Changes apply within seconds of saving the file.")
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
                    Text("Current: " + [model.wifiName, model.status?.fresh == true ? (model.status?.network ?? "Unknown") : "Unknown"]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                    ForEach(model.policy.networks, id: \.self) { network in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                TextField("Name, e.g. Office", text: model.name(of: network))
                                Text(network).font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                model.policy.networks.removeAll { $0 == network }
                                model.policy.networkNames[network] = nil
                            } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                            .accessibilityLabel("Remove network")
                        }
                    }
                    Button("Add Current Network", action: model.addNetwork)
                        .disabled(model.status?.fresh != true || model.status?.network == nil)
                    Text("Follow Schedule blocks when the schedule OR a saved gateway matches.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.trailing, 2)
                .disabled(!model.installed)
            }
            // A MenuBarExtra window sizes to its content, and a ScrollView with only a
            // maximum height collapses to zero there; give it a fixed height instead.
            .frame(height: 340)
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
