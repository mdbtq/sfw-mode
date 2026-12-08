import SwiftUI
import Combine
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
    /// Which panel sections are expanded; kept here, in memory only, so it survives closing the panel.
    @Published var scheduleExpanded = false
    @Published var networksExpanded = false
    private let location = CLLocationManager()
    private var timer: Timer?
    /// The policy as last read from or written to disk; autosave skips a policy equal to it.
    private var savedPolicy: Policy?
    private var autosave: AnyCancellable?

    init() {
        load()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        // Every edit saves itself once typing pauses, so a half-typed time is not reported as an error.
        autosave = $policy.debounce(for: .milliseconds(800), scheduler: RunLoop.main)
            .sink { [weak self] policy in self?.save(policy) }
    }

    func load() {
        let path = base.appendingPathComponent("config/policy.json")
        do {
            policy = try JSONDecoder().decode(Policy.self, from: Data(contentsOf: path))
            savedPolicy = policy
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

    /// The saved name of a network, or nil when it has none.
    func displayName(of network: String) -> String? {
        let name = policy.networkNames[network, default: ""].trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    /// The gateway fingerprint the service currently sees, if its status is fresh.
    var currentNetwork: String? { status?.fresh == true ? status?.network : nil }

    /// One line for the collapsed Schedule section, e.g. "Mon–Fri · 08:00–17:30".
    var scheduleSummary: String {
        guard policy.scheduleEnabled else { return "Off" }
        guard !policy.days.isEmpty else { return "No days" }
        return "\(dayRanges) · \(policy.start)–\(policy.end)"
    }

    /// Days 1 (Monday) to 7 (Sunday), with runs of three or more joined as a range.
    private var dayRanges: String {
        if policy.days.count == 7 { return "Every day" }
        let symbols = Calendar.current.shortWeekdaySymbols
        var runs: [[Int]] = []
        for day in policy.days.sorted() {
            if let last = runs.last?.last, day == last + 1 { runs[runs.count - 1].append(day) }
            else { runs.append([day]) }
        }
        return runs.flatMap { run -> [String] in
            let names = run.map { symbols[$0 % 7] }
            return run.count > 2 ? ["\(names[0])–\(names[names.count - 1])"] : names
        }.joined(separator: ", ")
    }

    /// One line for the collapsed Networks section, e.g. "2 saved · Office, Home".
    var networksSummary: String {
        guard !policy.networks.isEmpty else { return "None" }
        let count = "\(policy.networks.count) saved"
        let names = policy.networks.compactMap(displayName(of:))
        return names.isEmpty ? count : "\(count) · \(names.joined(separator: ", "))"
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

    private static let invalidTimes = "Not saved: use HH:mm and different start and end times."

    /// Save any pending edit at once, e.g. before quitting.
    func saveNow() { save(policy) }

    private func save(_ candidate: Policy) {
        guard installed else { return }
        guard candidate != savedPolicy else {
            // Undoing an invalid edit leaves nothing to save, but the warning about it no longer applies.
            if message == Self.invalidTimes { message = "" }
            return
        }
        guard matches(candidate.start, #"^(?:[01][0-9]|2[0-3]):[0-5][0-9]$"#),
              matches(candidate.end, #"^(?:[01][0-9]|2[0-3]):[0-5][0-9]$"#),
              !candidate.scheduleEnabled || candidate.start != candidate.end else {
            message = Self.invalidTimes
            return
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(candidate).write(to: base.appendingPathComponent("config/policy.json"), options: .atomic)
            savedPolicy = candidate
            message = ""
        } catch {
            message = "Could not save: \(error.localizedDescription)"
        }
    }

    func changeMode(_ mode: String) {
        // Switch at once, without waiting for autosave, and without an invalid edit (e.g. a bad time) holding it up.
        guard installed else { return }
        let path = base.appendingPathComponent("config/policy.json")
        do {
            var saved = try JSONDecoder().decode(Policy.self, from: Data(contentsOf: path))
            saved.mode = mode
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(saved).write(to: path, options: .atomic)
            savedPolicy = saved
            policy.mode = mode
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

    /// Add the current network; returns its fingerprint when it was added.
    @discardableResult
    func addNetwork() -> String? {
        guard let network = currentNetwork else { return nil }
        if location.authorizationStatus == .notDetermined {
            location.requestWhenInUseAuthorization()
        }
        guard !policy.networks.contains(network), policy.networks.count < 30 else { return nil }
        policy.networks.append(network)
        policy.networkNames[network] = wifiName ?? ""
        return network
    }

    func removeNetwork(_ network: String) {
        policy.networks.removeAll { $0 == network }
        policy.networkNames[network] = nil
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
    /// The saved network whose name is being edited; only that row shows a text field.
    @State private var editingNetwork: String?
    @FocusState private var focusedNetwork: String?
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

            VStack(spacing: 8) {
                Card {
                    HStack(spacing: 8) {
                        SectionIcon(symbol: "list.bullet")
                        Text("Blocked Domains")
                        Spacer(minLength: 8)
                        Button("Edit Domains…", action: model.openDomains)
                            .controlSize(.small)
                            .help(domainsHelp)
                    }
                    .frame(minHeight: 20)
                }
                DisclosureCard(title: "Schedule", symbol: "calendar", summary: model.scheduleSummary,
                               isExpanded: $model.scheduleExpanded, isOn: $model.policy.scheduleEnabled) {
                    schedule
                }
                DisclosureCard(title: "Networks", symbol: "network", summary: model.networksSummary,
                               isExpanded: $model.networksExpanded) {
                    networks
                }
            }
            .disabled(!model.installed)

            if !model.message.isEmpty {
                Text(model.message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Toggle("Open at Login", isOn: Binding(get: { model.loginEnabled }, set: { model.setLogin($0) }))
                    .toggleStyle(.checkbox)
                Spacer()
                Button("Quit") {
                    model.saveNow()
                    NSApplication.shared.terminate(nil)
                }
                    .help("DNS-only. Quitting the menu bar does not pause blocking.")
            }
            .controlSize(.small)
        }
        .padding(16)
        // Wide enough for a full schedule summary and a network's name and fingerprint on one line.
        .frame(width: 420)
        // Leaving the name field (e.g. tabbing to another control) confirms the edit, like Return does.
        .onChange(of: focusedNetwork) { [previous = focusedNetwork] focused in
            if let previous, previous == editingNetwork, focused != previous { editingNetwork = nil }
        }
    }

    private var domainsHelp: String {
        guard let status = model.status, status.fresh, let count = status.configured else { return model.domainsFile.path }
        return "\(count) domain(s) in \(model.domainsFile.path)"
    }

    private var schedule: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                ForEach(1...7, id: \.self) { day in
                    let selected = model.policy.days.contains(day)
                    let button = Button {
                        if selected { model.policy.days.removeAll { $0 == day } }
                        else { model.policy.days.append(day); model.policy.days.sort() }
                    } label: {
                        Text(weekdays[day - 1]).frame(maxWidth: .infinity)
                    }
                    Group {
                        if selected { button.buttonStyle(.borderedProminent) } else { button.buttonStyle(.bordered) }
                    }
                    .accessibilityLabel(Calendar.current.weekdaySymbols[(day % 7)])
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            HStack(spacing: 6) {
                Text("Hours").foregroundStyle(.secondary)
                Spacer()
                TextField("Start", text: $model.policy.start).frame(width: 56)
                Text("–").foregroundStyle(.secondary)
                TextField("End", text: $model.policy.end).frame(width: 56)
            }
            .font(.body.monospacedDigit())
            .multilineTextAlignment(.center)
            .help("24-hour time, e.g. 08:00 to 17:30. An end before the start runs overnight.")
        }
        // Keep the days and hours visible but inert while the schedule is off.
        .disabled(!model.policy.scheduleEnabled)
    }

    private var networks: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.policy.networks.isEmpty {
                Text("Follow Schedule also blocks while you are on a saved network.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                networkList
            }
            Button {
                // Without a known Wi-Fi name, open the new row for naming straight away.
                if let added = model.addNetwork(), model.displayName(of: added) == nil { editingNetwork = added }
            } label: {
                Label("Add Current Network", systemImage: "plus")
            }
            .controlSize(.small)
            .disabled(addNetworkUnavailable != nil)
            .help(addNetworkUnavailable ?? addNetworkHelp)
        }
    }

    /// Why the current network cannot be added, or nil when it can.
    private var addNetworkUnavailable: String? {
        guard let current = model.currentNetwork else { return "No network detected." }
        if model.policy.networks.contains(current) { return "The current network is already saved." }
        if model.policy.networks.count >= 30 { return "You can save up to 30 networks." }
        return nil
    }

    private var addNetworkHelp: String {
        "Add " + [model.wifiName, model.currentNetwork].compactMap { $0 }.joined(separator: " · ")
    }

    /// A MenuBarExtra window sizes to its content, and a ScrollView with only a maximum
    /// height collapses to zero there; so short lists render inline and long ones get a fixed height.
    @ViewBuilder private var networkList: some View {
        let rows = VStack(alignment: .leading, spacing: 8) {
            ForEach(model.policy.networks, id: \.self) { network in
                networkRow(network).id(network)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        if model.policy.networks.count > 5 {
            ScrollViewReader { proxy in
                ScrollView { rows }
                    .frame(height: 180)
                    .onChange(of: editingNetwork) { network in
                        if let network { proxy.scrollTo(network) }
                    }
            }
        } else {
            rows
        }
    }

    @ViewBuilder private func networkRow(_ network: String) -> some View {
        let name = model.displayName(of: network)
        if editingNetwork == network {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    TextField("Name, e.g. Office", text: model.name(of: network))
                        .textFieldStyle(.roundedBorder)
                        .focused($focusedNetwork, equals: network)
                        .onSubmit { editingNetwork = nil }
                        .onAppear { DispatchQueue.main.async { focusedNetwork = network } }
                    Button { editingNetwork = nil } label: {
                        Label("Done", systemImage: "checkmark.circle.fill")
                    }
                    .help("Done")
                    Button(role: .destructive) { remove(network) } label: {
                        Label("Remove Network", systemImage: "trash")
                    }
                    .help("Remove network")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                Fingerprint(network: network)
            }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                // A long name truncates; the fingerprint always shows in full.
                Text(name ?? "Unnamed network")
                    .foregroundStyle(name == nil ? HierarchicalShapeStyle.secondary : .primary)
                    .lineLimit(1)
                Fingerprint(network: network).fixedSize()
                Spacer(minLength: 8)
                if network == model.currentNetwork {
                    Text("Current").font(.caption).foregroundStyle(.secondary)
                }
                Button { editingNetwork = network } label: {
                    Label("Rename \(name ?? "network")", systemImage: "pencil")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Rename")
            }
            .contentShape(Rectangle())
            .contextMenu {
                Button("Rename") { editingNetwork = network }
                Button("Remove", role: .destructive) { remove(network) }
            }
            .accessibilityElement(children: .contain)
            .accessibilityAction(named: "Remove Network") { remove(network) }
        }
    }

    private func remove(_ network: String) {
        if editingNetwork == network { editingNetwork = nil }
        model.removeNetwork(network)
    }
}

/// A rounded group, in the spirit of System Settings and Control Center.
private struct Card<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
    }
}

/// A card whose header shows a one-line summary and expands to the full controls.
private struct DisclosureCard<Content: View>: View {
    let title: String
    let symbol: String
    let summary: String
    @Binding var isExpanded: Bool
    /// An optional switch at the end of the header, reachable while collapsed.
    var isOn: Binding<Bool>?
    @ViewBuilder let content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Card {
            HStack(spacing: 8) {
                Button { isExpanded.toggle() } label: {
                    HStack(spacing: 8) {
                        SectionIcon(symbol: symbol)
                        Text(title).fixedSize()
                        Spacer(minLength: 8)
                        Text(summary).foregroundStyle(.secondary).lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isExpanded)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityValue(summary)
                .accessibilityHint(isExpanded ? "Collapses the section." : "Expands the section.")
                if let isOn {
                    Toggle("Use \(title)", isOn: isOn)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .labelsHidden()
                }
            }
            .frame(minHeight: 20)
            if isExpanded {
                content().padding(.top, 10)
            }
        }
    }
}

private struct SectionIcon: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 16)
    }
}

private struct Fingerprint: View {
    let network: String

    var body: some View {
        Text(network).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(1)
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
