import CameraHub
import SwiftUI

/// First run: where should the hub live?
struct WelcomeView: View {
    @Environment(AppModel.self) private var model
    @State private var showPairing = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("CameraMCP").font(.largeTitle.bold())
                    Text("A camera, and the hub for what you connect to it: a gimbal, a browser on your Mac, an AI agent.")
                        .font(.callout).foregroundStyle(Theme.muted)
                }
                .padding(.top, 24)

                choice(icon: "iphone.radiowaves.left.and.right", title: "Use this iPhone as the hub",
                       badge: "Recommended",
                       text: "The phone connects straight to the gimbal over Bluetooth. Your Mac, other devices and agents connect to the phone.",
                       button: "Start", primary: true) { model.becomeHost() }

                choice(icon: "laptopcomputer", title: "Join CameraMCP on a Mac",
                       badge: nil,
                       text: "The Mac holds the gimbal's Bluetooth link and runs CameraMCP. This phone joins it over Wi-Fi.",
                       button: "Scan its QR code", primary: false) { showPairing = true }

                Text("You can switch later in the Connect screen.").font(.footnote).foregroundStyle(Theme.muted)
            }
            .padding(20)
        }
        .background(Theme.bg)
        .sheet(isPresented: $showPairing) { PairingView(isOnboarding: false) }
    }

    private func choice(icon: String, title: String, badge: String?, text: String, button: String, primary: Bool,
                        action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.title2).foregroundStyle(Theme.accent).frame(width: 34)
                Text(title).font(.headline)
                Spacer()
                if let badge {
                    Text(badge.uppercased()).font(.system(size: 11, weight: .bold)).padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Theme.ok.opacity(0.2), in: Capsule()).foregroundStyle(Theme.ok)
                }
            }
            Text(text).font(.callout).foregroundStyle(Theme.muted)
            if primary {
                Button(button, action: action).buttonStyle(PrimaryButtonStyle())
            } else {
                Button(button, action: action).buttonStyle(SecondaryButtonStyle())
            }
        }
        .padding(16)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.line))
    }
}

/// Addresses for clients that ask the user to enter a server URL directly.
struct ManualConnectionCard: View {
    @Environment(AppModel.self) private var model
    let hub: LabHub
    @State private var copied: String?
    @State private var confirmSwitch = false

    var body: some View {
        Card(title: "MCP server addresses", trailing: AnyView(servingPill)) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Use one of these addresses when a local app or script asks for the CameraMCP server URL.")
                    .font(.callout).foregroundStyle(Theme.muted)
                if let msg = hub.serverMessage {
                    Text(msg).font(.callout).foregroundStyle(Theme.danger)
                }
                if hub.port != Int(LabHub.defaultPort) {
                    Text("Port \(String(LabHub.defaultPort)) was busy, so the hub is on \(String(hub.port)). Saved setups that use \(String(LabHub.defaultPort)) won't reach it.")
                        .font(.callout).foregroundStyle(Theme.warn)
                }
                if hub.addresses.isEmpty {
                    Text("This phone has no network address yet. Join a Wi-Fi network, or turn on Tailscale to reach it over the internet.")
                        .font(.callout).foregroundStyle(Theme.muted)
                }
                ForEach(hub.addresses, id: \.reach.id) { a in addressRow(a.reach, url: a.mcp) }
                Text("Apps need your approval or a token from Connect → Manage access. Local HTTP traffic is unencrypted. Use a trusted network.")
                    .font(.footnote).foregroundStyle(Theme.muted)
                if model.gimbalAddOn {
                    Button("Join a Mac instead") { confirmSwitch = true }.buttonStyle(ChipButtonStyle())
                }
            }
        }
        .confirmationDialog("Stop hosting the hub on this iPhone?", isPresented: $confirmSwitch, titleVisibility: .visible) {
            Button("Stop hosting", role: .destructive) { model.resetRole() }
        } message: {
            Text("The gimbal is released and connected devices drop off. You can then join CameraMCP on a Mac.")
        }
    }

    private var servingPill: some View {
        HStack(spacing: 6) {
            StatusDot(color: hub.isServing ? Theme.ok : Theme.danger)
            Text(hub.isServing ? "On · port \(String(hub.port))" : "Off").font(.caption.weight(.semibold))
        }
    }

    private func addressRow(_ reach: HubNetwork.Reach, url: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: reach.kind == .tailscale ? "globe" : reach.kind == .hotspot ? "personalhotspot" : "wifi")
                    .foregroundStyle(Theme.accent).frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(reach.label).font(.callout.weight(.semibold))
                    Text(reach.hint).font(.caption).foregroundStyle(Theme.muted)
                }
                Spacer()
                CopyChip(text: url, copied: $copied)
            }
            Text(url).font(.caption.monospaced()).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 10))
    }
}

/// Everyone allowed in, in one list: apps signed in with Allow, tokens made here, paired
/// browsers. Each keeps its own access level; removing one ends its access at once.
struct AccessCard: View {
    @State private var confirmSignOut = false
    let hub: LabHub
    @State private var making = false

    var body: some View {
        Card(title: "Allowed connections") {
            VStack(alignment: .leading, spacing: 10) {
                let grants = hub.oauth.grants
                if grants.isEmpty {
                    Text("Nothing yet. Apps appear here when you tap Allow; browsers when you scan their code.")
                        .font(.footnote).foregroundStyle(Theme.muted)
                }
                ForEach(grants) { g in
                    HStack(spacing: 10) {
                        Image(systemName: Self.icon(g.kind)).foregroundStyle(Theme.accent).frame(width: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(g.clientName).font(.callout)
                            Text("\(Self.kindName(g.kind)) · \(g.access.name) · used \(g.lastUsed.formatted(.relative(presentation: .named)))")
                                .font(.caption2).foregroundStyle(Theme.muted)
                        }
                        Spacer()
                        Button("Remove", role: .destructive) { hub.oauth.revoke(g.id) }
                            .buttonStyle(ChipButtonStyle(tint: Theme.danger))
                    }
                }
                Button { making = true } label: { Label("Create token", systemImage: "key.horizontal") }
                    .buttonStyle(ChipButtonStyle())
                Text("A token is for a script, or Claude Code on the same Wi-Fi. Claude and other AI apps sign in with Allow instead.")
                    .font(.caption2).foregroundStyle(Theme.muted)
                if !grants.isEmpty {
                    Button("Sign out everyone", role: .destructive) { confirmSignOut = true }.buttonStyle(ChipButtonStyle())
                }
            }
        }
        .confirmationDialog("Sign out everyone?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out everyone", role: .destructive) { hub.signOutEveryone() }
        } message: {
            Text("Every app, token and paired browser loses access at once and must be allowed again.")
        }
        .sheet(isPresented: $making) { TokenMaker(hub: hub).presentationDetents([.medium, .large]) }
    }

    static func icon(_ k: HubOAuth.Grant.Kind) -> String {
        switch k {
        case .app: "sparkles"
        case .token: "key.horizontal"
        case .browser: "display"
        }
    }

    static func kindName(_ k: HubOAuth.Grant.Kind) -> String {
        switch k {
        case .app: "app"
        case .token: "token"
        case .browser: "browser"
        }
    }
}

/// Make a named token and show it once, with the Claude Code command that uses it.
struct TokenMaker: View {
    let hub: LabHub
    @Environment(\.dismiss) private var dismiss
    @State private var name = "Claude Code"
    @State private var access: Scope = .control
    @State private var token: String?
    @State private var copied: String?

    var body: some View {
        NavigationStack {
            Form {
                if let token {
                    Section {
                        Text(token).font(.caption.monospaced()).textSelection(.enabled)
                        CopyChip(text: token, copied: $copied, label: "Copy token")
                    } header: { Text("Shown once") } footer: {
                        Text("Only a fingerprint of it is kept on this phone. Lost it? Remove it in Manage access and make another.")
                    }
                    if let url = hub.addresses.first?.mcp {
                        let command = "claude mcp add --transport http cameramcp \"\(url)\" --header \"Authorization: Bearer \(token)\""
                        Section("Claude Code on this Wi-Fi") {
                            Text(command).font(.caption.monospaced()).textSelection(.enabled)
                            CopyChip(text: command, copied: $copied, label: "Copy command")
                        }
                    }
                } else {
                    Section("Name") { TextField("e.g. Claude Code on my Mac", text: $name) }
                    Section {
                        Picker("Access", selection: $access) {
                            Text("Read").tag(Scope.read)
                            Text("Control").tag(Scope.control)
                            Text("Admin").tag(Scope.admin)
                        }
                        .pickerStyle(.segmented)
                    } header: { Text("Access") } footer: {
                        Text(access == .read ? "Look only: status, pictures, meters."
                             : access == .control ? "Use the camera and accessories."
                             : "Everything, including rules and add-ons.")
                    }
                    Button("Create token") { token = hub.oauth.createToken(name: name, access: access) }
                }
            }
            .navigationTitle("Token").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

/// Copy a text, saying so for a moment.
struct CopyChip: View {
    let text: String
    @Binding var copied: String?
    var label = "Copy"

    var body: some View {
        Button {
            UIPasteboard.general.string = text
            copied = text
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                if copied == text { copied = nil }
            }
        } label: {
            Label(copied == text ? "Copied" : label, systemImage: copied == text ? "checkmark" : "doc.on.doc")
        }
        .buttonStyle(ChipButtonStyle())
    }
}

/// A QR code drawn from its modules, crisp at any size.
struct QRCodeView: View {
    let text: String

    var body: some View {
        let modules = HubNetwork.qrModules(text) ?? []
        Canvas { ctx, size in
            let n = modules.count
            guard n > 0 else { return }
            let quiet = 2, cell = min(size.width, size.height) / CGFloat(n + quiet * 2)
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
            var dark = Path()
            for (y, row) in modules.enumerated() {
                for (x, on) in row.enumerated() where on {
                    dark.addRect(CGRect(x: CGFloat(x + quiet) * cell, y: CGFloat(y + quiet) * cell, width: cell + 0.3, height: cell + 0.3))
                }
            }
            ctx.fill(dark, with: .color(Theme.accentInk))
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel("QR code for the hub link")
    }
}

/// How an agent such as Claude reaches the hub's MCP endpoint: through the relay from anywhere
/// (end-to-end encrypted) when that is on, otherwise straight to the phone on the same Wi-Fi.
struct AgentCard: View {
    let hub: LabHub
    @State private var copied = false
    @State private var copiedLink = false
    @State private var aiApp = AIApp.claude

    private var relay: RelayLink { hub.relay }
    /// Through the relay agents sign in with OAuth (approved on this phone).
    private var relayURL: String? { relay.status == .online ? relay.connectorURL : nil }

    var body: some View {
        Card(title: "Claude, ChatGPT and other AI", trailing: AnyView(statusPill)) {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Reach this iPhone over the internet", isOn: Binding(get: { relay.enabled }, set: { relay.setEnabled($0) }))
                    .font(.callout)
                    .tint(Theme.accent)
                    .disabled(!relay.config.isConfigured)
                switch relay.status {
                case .off:
                    Text(relay.config.isConfigured
                         ? "Enable remote access to connect through \(relay.config.domain) while CameraMCP is open. The connection is encrypted between the AI app and this phone."
                         : "This build supports local access. Internet access requires a configured relay.")
                        .font(.footnote).foregroundStyle(Theme.muted)
                case .connecting:
                    Text("Connecting to the relay…").font(.footnote).foregroundStyle(Theme.muted)
                case .certifying:
                    Text("Getting this phone's certificate. The first time takes up to a minute.").font(.footnote).foregroundStyle(Theme.muted)
                case .failed(let message):
                    Text(message).font(.footnote).foregroundStyle(Theme.danger)
                case .online:
                    EmptyView()
                }
                if let url = relayURL, let connector = relay.connectorURL {
                    addToAI(connector)
                    command(url, hint: "Claude Code on a computer: run this, then approve it here when it asks.")
                } else {
                    Text("For Claude Code on the same Wi-Fi, open Connect → Manage access → Create token and use the command shown there.")
                        .font(.footnote).foregroundStyle(Theme.muted)
                }
            }
        }
    }

    private var statusPill: some View {
        let (color, text): (Color, String) = switch relay.status {
        case .off: (Theme.muted, "Wi-Fi only")
        case .connecting, .certifying: (Theme.warn, "Starting")
        case .online: (Theme.ok, "Anywhere")
        case .failed: (Theme.danger, "Problem")
        }
        return HStack(spacing: 6) {
            StatusDot(color: color, pulsing: relay.status == .connecting || relay.status == .certifying)
            Text(text).font(.caption.weight(.semibold))
        }
    }

    enum AIApp: String, CaseIterable, Identifiable {
        case claude = "Claude", chatgpt = "ChatGPT", other = "Other"
        var id: String { rawValue }
    }

    /// Claude's install link: opens claude.ai with the custom-connector form already filled in.
    /// It only fills the form; the person still confirms in Claude and then taps Allow here.
    static func claudeInstallURL(_ connector: String) -> URL? {
        guard var c = URLComponents(string: "https://claude.ai/customize/connectors") else { return nil }
        c.queryItems = [URLQueryItem(name: "modal", value: "add-custom-connector"),
                        URLQueryItem(name: "connectorName", value: "CameraMCP"),
                        URLQueryItem(name: "connectorUrl", value: connector)]
        // URLComponents leaves ":" and "/" alone in values; the form wants the URL fully encoded.
        let query = c.percentEncodedQuery ?? ""
        c.percentEncodedQuery = query.replacingOccurrences(of: ":", with: "%3A").replacingOccurrences(of: "/", with: "%2F")
        return c.url
    }

    /// The keyless link, for any AI app that connects to MCP servers with sign-in (OAuth):
    /// Claude (one tap), ChatGPT, others. Signing in asks for Allow on this phone (HubOAuth).
    private func addToAI(_ url: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Add to an AI app").font(.callout.weight(.semibold))
            Picker("App", selection: $aiApp) {
                ForEach(AIApp.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            switch aiApp {
            case .claude:
                if let install = Self.claudeInstallURL(url) {
                    Link(destination: install) { Label("Add to Claude", systemImage: "plus.circle.fill") }
                        .buttonStyle(PrimaryButtonStyle())
                    steps(["Opens Claude with CameraMCP filled in: click Add, then Connect.",
                           "Tap Allow here when asked.",
                           "It's then in your Claude everywhere: web, desktop and the Claude app."])
                    FlowLayout(spacing: 8) {
                        ShareLink(item: install) { Label("Send to a computer", systemImage: "laptopcomputer.and.arrow.down") }
                            .buttonStyle(ChipButtonStyle())
                        copyLinkButton(url)
                    }
                }
            case .chatgpt:
                steps(["Copy the link.",
                       "In ChatGPT on the web: Settings → Plugins (it was Connectors), add a custom MCP server and paste the link. Needs a paid plan.",
                       "Sign in when ChatGPT asks, then tap Allow here."])
                FlowLayout(spacing: 8) {
                    copyLinkButton(url)
                    ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }.buttonStyle(ChipButtonStyle())
                    Link(destination: URL(string: "https://chatgpt.com")!) {
                        Label("Open ChatGPT", systemImage: "arrow.up.right.square")
                    }.buttonStyle(ChipButtonStyle())
                }
            case .other:
                steps(["Any app that adds remote MCP servers with sign-in (OAuth) works: Cursor, VS Code, and more.",
                       "Paste the link as the server URL, then tap Allow here."])
                FlowLayout(spacing: 8) {
                    copyLinkButton(url)
                    ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }.buttonStyle(ChipButtonStyle())
                }
            }
            Text(url).font(.caption.monospaced()).foregroundStyle(Theme.muted).lineLimit(2).textSelection(.enabled)
            Text("The link alone can't control anything: every new app needs your Allow on this iPhone. Works while CameraMCP is open.")
                .font(.caption2).foregroundStyle(Theme.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 10))
    }

    private func steps(_ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
                Text("\(i + 1). \(line)")
            }
        }
        .font(.footnote).foregroundStyle(Theme.muted)
    }

    private func copyLinkButton(_ url: String) -> some View {
        Button {
            UIPasteboard.general.string = url
            copiedLink = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                copiedLink = false
            }
        } label: {
            Label(copiedLink ? "Copied" : "Copy link", systemImage: copiedLink ? "checkmark" : "doc.on.doc")
        }.buttonStyle(ChipButtonStyle())
    }

    private func command(_ url: String, hint: String) -> some View {
        let command = "claude mcp add --transport http cameramcp \"\(url)\""
        return VStack(alignment: .leading, spacing: 6) {
            Text(hint).font(.caption).foregroundStyle(Theme.muted)
            Text(command).font(.caption.monospaced()).lineLimit(4)
            FlowLayout(spacing: 8) {
                Button {
                    UIPasteboard.general.string = command
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                }.buttonStyle(ChipButtonStyle())
                ShareLink(item: command) { Label("Share", systemImage: "square.and.arrow.up") }.buttonStyle(ChipButtonStyle())
                ShareLink(item: url) { Label("URL", systemImage: "link") }.buttonStyle(ChipButtonStyle())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 10))
    }
}

/// Wrapping row of chips.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxX: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > 0 && x + sz.width > width { x = 0; y += rowH + spacing; rowH = 0 }
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
            maxX = max(maxX, x - spacing)
        }
        return CGSize(width: min(maxX, width), height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > bounds.minX && x + sz.width > bounds.maxX { x = bounds.minX; y += rowH + spacing; rowH = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
        }
    }
}
