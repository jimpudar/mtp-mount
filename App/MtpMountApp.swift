// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import SwiftUI

private let repoURL = URL(string: "https://github.com/henrik242/mtp-mount")!

/// Owns the controller and the launch lifecycle. The helper relaunches the app
/// with `--sync-domains` just to register a Finder location and quit; that must
/// show no UI at all (no menu bar icon, no Dock, no window), unless the user
/// has yet to enable the extension, in which case the app stays to guide them.
/// `--uninstall` (run by Homebrew) is headless too.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    let controller = DomainController()
    private let isUninstall = CommandLine.arguments.contains(MtpAgentConfig.uninstallArgument)
    @Published private(set) var headless = CommandLine.arguments.contains(MtpAgentConfig.syncDomainsArgument)
        || CommandLine.arguments.contains(MtpAgentConfig.uninstallArgument)

    func applicationWillFinishLaunching(_ notification: Notification) {
        // LSUIElement already makes this an accessory (menu-bar) app; for the
        // headless sync-launch go further so nothing is drawn at all.
        if headless { NSApp.setActivationPolicy(.prohibited) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            if isUninstall {
                await controller.removeEverythingButTheApp()
                exit(0)
            }
            await controller.register()
            if headless {
                if await controller.needsFirstEnable() {
                    NSApp.setActivationPolicy(.accessory)
                    headless = false
                } else {
                    NSApp.terminate(nil)
                }
            } else if !controller.extensionEnabledOnce {
                controller.requestWindow()
            }
        }
    }

    /// Opening the app again while it runs shows its window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !headless { controller.requestWindow() }
        return false
    }

    /// A menu-bar app must outlive its windows (and its popover): closing the
    /// last one must not quit it, or it would vanish from the menu bar.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct MtpMountApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // The menu bar item is the primary surface. Hidden for the headless
        // sync-launch (the helper relaunching us just to register a location),
        // which also runs at .prohibited so nothing else is drawn.
        MenuBarExtra(isInserted: .constant(!appDelegate.headless)) {
            MenuContent().environmentObject(appDelegate.controller)
        } label: {
            MenuBarLabel(controller: appDelegate.controller)
        }
        .menuBarExtraStyle(.window)

        Window("MtpMount", id: "status") {
            StatusWindow().environmentObject(appDelegate.controller)
                .frame(minWidth: 460, minHeight: 320)
                .onAppear(perform: showWindowChrome)
                .onDisappear(perform: hideWindowChromeWhenIdle)
        }
        .windowResizability(.contentSize)
        .defaultSize(width: 480, height: 400)
        .commands { AppCommands(controller: appDelegate.controller) }

        Settings {
            TroubleshootingView().environmentObject(appDelegate.controller)
                .onAppear(perform: showWindowChrome)
                .onDisappear(perform: hideWindowChromeWhenIdle)
        }
    }
}

/// A menu-bar app has no menu bar of its own. So while one of our real windows
/// is open, become a regular app (menu bar + Dock icon appear); when the last
/// one closes, drop back to accessory (menu-bar-only, no Dock icon).
@MainActor private func showWindowChrome() {
    NSApp.setActivationPolicy(.regular)
    NSApp.activate()
}

/// Bring the status window forward. Activation is cooperative, so when the
/// request didn't come from a click macOS may decline it; then at least put
/// the window on top.
@MainActor private func bringStatusWindowForward() {
    showWindowChrome()
    DispatchQueue.main.async {
        NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("status") == true }?
            .orderFrontRegardless()
    }
}

@MainActor private func hideWindowChromeWhenIdle() {
    Task { @MainActor in
        // Let the closing window leave `windows` first.
        try? await Task.sleep(for: .milliseconds(150))
        let hasTitledWindow = NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) }
        if !hasTitledWindow { NSApp.setActivationPolicy(.accessory) }
    }
}

// MARK: - Menu bar

/// The menu bar icon: a template SF Symbol that flips to a warning variant when
/// something needs attention. Also the one place the status is polled for the
/// app's lifetime, so the icon stays current while everything is closed.
private struct MenuBarLabel: View {
    @ObservedObject var controller: DomainController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let connected = controller.rows.filter(\.connected).count
        Image(systemName: controller.needsAttention ? "cable.connector.slash" : "cable.connector")
            .accessibilityLabel(controller.needsAttention
                ? "MtpMount — attention needed"
                : "MtpMount — \(connected) location\(connected == 1 ? "" : "s") connected")
            .task {
                while !Task.isCancelled {
                    await controller.refresh()
                    try? await Task.sleep(for: .seconds(5))
                }
            }
            // Window requests: first launch, reopening the app, and the first
            // device that needs the extension enabled. `initial` catches a
            // request made before the label existed (after a background launch).
            .onChange(of: controller.windowRequests, initial: true) { _, requests in
                guard requests > 0 else { return }
                openWindow(id: "status")
                bringStatusWindowForward()
            }
    }
}

/// The popover shown from the menu bar: warnings, the device list, and a footer.
private struct MenuContent: View {
    @EnvironmentObject var controller: DomainController
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("MtpMount").font(.headline)

            WarningsView(compact: true)

            if controller.rows.isEmpty {
                Label(controller.checked ? "No device connected" : "Checking for devices…",
                      systemImage: controller.checked ? "cable.connector" : "ellipsis.circle")
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(controller.rows) { DeviceRowView(row: $0, compact: true) }
                }
            }

            Divider()

            // Rows reach closer to the edge than the content, as in a menu.
            VStack(alignment: .leading, spacing: 0) {
                Button("Open Window") { openWindow(id: "status"); activate() }
                Button("Troubleshooting…") { openSettings(); activate() }
                Divider().padding(.vertical, 5).padding(.horizontal, 8)
                Button("About MtpMount") { showAboutPanel() }
                Button("Quit MtpMount") { NSApp.terminate(nil) }
            }
            .buttonStyle(MenuRowStyle())
            .padding(.horizontal, -8)
        }
        .padding(14)
        .frame(width: 320)
        .task { await controller.refresh() }
    }

    private func activate() { NSApp.activate() }
}

/// A full-width row that highlights under the pointer, like a native menu item.
private struct MenuRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Row(configuration: configuration)
    }

    private struct Row: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            let highlighted = hovering && isEnabled
            configuration.label
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .foregroundStyle(highlighted ? Color.white : isEnabled ? Color.primary : Color.secondary)
                .background(RoundedRectangle(cornerRadius: 5)
                    .fill(highlighted ? Color.accentColor : Color.clear))
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}

// MARK: - Status window

private struct StatusWindow: View {
    @EnvironmentObject var controller: DomainController

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            WarningsView()

            if controller.rows.isEmpty {
                if !controller.checked {
                    ContentUnavailableView { Label("Checking for devices…", systemImage: "ellipsis.circle") }
                } else if controller.problem == .none {
                    ContentUnavailableView {
                        Label("No Device Connected", systemImage: "cable.connector")
                    } description: {
                        Text("Connect an MTP device (phone, camera, GPS, music player…) with a USB data cable and unlock it. On a phone, choose “File transfer” in the USB notification."
                             + (controller.extensionEnabledOnce ? "" : "\n\nMtpMount will then ask you to allow it in Finder, once."))
                    }
                }
            } else {
                List(controller.rows) { row in
                    DeviceRowView(row: row, compact: false)
                        .listRowSeparator(.visible)
                }
                .listStyle(.inset)
            }

            if let message = controller.message {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .task {
            while !Task.isCancelled {
                await controller.refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}

// MARK: - Shared pieces

/// The actionable warnings, shared by the popover and the window.
private struct WarningsView: View {
    @EnvironmentObject var controller: DomainController
    var compact: Bool = false

    private var enableSteps: (button: String, steps: String) {
        if #available(macOS 15, *) {
            ("Open System Settings", """
             1. Click Open System Settings.
             2. Under Extensions, click ⓘ next to MtpMount. If it's not there, look under File Providers.
             3. Turn on File Provider.
             """)
        } else {
            ("Open in Finder", """
             1. Click Open in Finder.
             2. Click Enable at the top of the Finder window.
             """)
        }
    }

    var body: some View {
        if !controller.isInApplicationsFolder {
            Notice(symbol: "exclamationmark.triangle.fill", tint: .orange,
                   title: "Move MtpMount to Applications",
                   detail: "MtpMount must run from the Applications folder. Quit it, drag it to Applications, and open it from there.")
        }
        if controller.rows.contains(where: \.needsEnabling) {
            Notice(symbol: "puzzlepiece.extension.fill", tint: .orange,
                   title: "Allow MtpMount in Finder",
                   detail: compact
                       ? "macOS asks once before an app can add a location to Finder."
                       : """
                         macOS asks once before an app can add a location to Finder, as with Dropbox or Google Drive.
                         \(enableSteps.steps)
                         Your device then opens in Finder.
                         """) {
                Button(enableSteps.button) { Task { await controller.startEnabling() } }
                    .buttonStyle(.borderedProminent)
            }
        }
        ProblemNotice(problem: controller.problem)
        if !controller.ignoredDevices.isEmpty {
            if compact {
                Label("Left to Image Capture: " + controller.ignoredDevices.joined(separator: ", "),
                      systemImage: "camera")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Notice(symbol: "camera", tint: .secondary,
                       title: "Left to Image Capture: " + controller.ignoredDevices.joined(separator: ", "),
                       detail: "Cameras are for Photos and Image Capture, so MtpMount doesn't open them.")
            }
        }
    }
}

private struct ProblemNotice: View {
    let problem: AgentProblem

    var body: some View {
        switch problem {
        case .none:
            EmptyView()
        case .busy(let message):
            Notice(symbol: "hand.raised.fill", tint: .orange, title: "A device is in use by another app",
                   detail: message.isEmpty
                       ? "Quit Image Capture, Android File Transfer, OpenMTP or the device maker's sync app, then reconnect."
                       : message)
        case .agentUnavailable:
            Notice(symbol: "exclamationmark.octagon.fill", tint: .red, title: "The MtpMount helper isn't running",
                   detail: "Open Settings (⌘,) and choose “Reinstall Helper”.")
        case .error(let message):
            Notice(symbol: "exclamationmark.triangle.fill", tint: .red, title: "Device error", detail: message)
        }
    }
}

/// One storage area, with its own Show in Finder action.
private struct DeviceRowView: View {
    @EnvironmentObject var controller: DomainController
    let row: DeviceRow
    var compact: Bool = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: row.connected ? "externaldrive.fill" : "externaldrive")
                .foregroundStyle(row.connected ? Color.accentColor : Color.secondary)
                .font(compact ? .body : .title3)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.name).fontWeight(.medium)
                    .fixedSize(horizontal: false, vertical: true)
                if !compact {
                    Text(row.connected ? "Connected" : "Not connected")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("Show in Finder") { Task { await controller.showInFinder(row) } }
                .controlSize(compact ? .small : .regular)
                .disabled(!row.connected)
                .accessibilityLabel("Show \(row.name) in Finder")
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Settings (Troubleshooting)

private struct TroubleshootingView: View {
    @EnvironmentObject var controller: DomainController
    @State private var confirmReset = false
    @State private var confirmUninstall = false

    var body: some View {
        Form {
            Section("Helper") {
                LabeledContent("Status") {
                    Label(controller.agentLoaded ? "Installed" : "Not installed",
                          systemImage: controller.agentLoaded ? "checkmark.circle" : "xmark.circle")
                        .foregroundStyle(controller.agentLoaded ? Color.green : Color.secondary)
                }
                Button("Reinstall Helper") { Task { await controller.registerAgent(force: true) } }
            }
            Section("Finder") {
                Button("Refresh Finder") { Task { await controller.signalAll() } }
                Button("Reset Locations…") { confirmReset = true }
                    .help("Removes and re-adds the Finder locations. Downloaded copies are discarded.")
            }
            Section {
                Button("Uninstall…", role: .destructive) { confirmUninstall = true }
                    .help("Removes the helper, the Finder locations and all settings, and moves MtpMount to the Trash.")
            }
            if let message = controller.message {
                Section { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .confirmationDialog("Reset the Finder locations? Downloaded copies are discarded.",
                            isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Reset", role: .destructive) { Task { await controller.reset() } }
            Button("Cancel", role: .cancel) { }
        }
        .confirmationDialog("Uninstall MtpMount? This removes its helper, Finder locations and settings, and moves the app to the Trash.",
                            isPresented: $confirmUninstall, titleVisibility: .visible) {
            Button("Uninstall", role: .destructive) { Task { await controller.uninstall() } }
            Button("Cancel", role: .cancel) { }
        }
    }
}

// MARK: - Menus

private struct AppCommands: Commands {
    @ObservedObject var controller: DomainController
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About MtpMount") { showAboutPanel() }
        }
        CommandGroup(replacing: .newItem) { }   // no documents: drop New/Open
        CommandGroup(replacing: .help) {
            Link("MtpMount on GitHub", destination: repoURL)
        }
        CommandMenu("Device") {
            Button("Status Window") { openWindow(id: "status") }
                .keyboardShortcut("0", modifiers: .command)
            Divider()
            Button("Refresh Finder") { Task { await controller.signalAll() } }
                .keyboardShortcut("r", modifiers: .command)
            Button("Open Finder Extension Settings…") { controller.openExtensionSettings() }
        }
    }
}

private func showAboutPanel() {
    let credits = NSMutableAttributedString(
        string: "Mounts MTP-over-USB devices as Finder locations.\n",
        attributes: [.font: NSFont.systemFont(ofSize: 11),
                     .foregroundColor: NSColor.secondaryLabelColor])
    credits.append(NSAttributedString(
        string: repoURL.absoluteString,
        attributes: [.font: NSFont.systemFont(ofSize: 11),
                     .link: repoURL,
                     .foregroundColor: NSColor.linkColor]))
    NSApp.orderFrontStandardAboutPanel(options: [
        .applicationName: "MtpMount",
        .applicationVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
        .version: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "",
        .credits: credits,
    ])
    NSApp.activate()
}

// MARK: - Notice

/// A status line: icon, title and an optional explanation/next step, read by
/// VoiceOver as one element.
private struct Notice<Actions: View>: View {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String?
    @ViewBuilder var actions: () -> Actions

    init(symbol: String, tint: Color, title: String, detail: String?,
         @ViewBuilder actions: @escaping () -> Actions) {
        self.symbol = symbol
        self.tint = tint
        self.title = title
        self.detail = detail
        self.actions = actions
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .font(.title3)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).bold()
                if let detail {
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                actions()
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private extension Notice where Actions == EmptyView {
    init(symbol: String, tint: Color, title: String, detail: String?) {
        self.init(symbol: symbol, tint: tint, title: title, detail: detail) { EmptyView() }
    }
}
