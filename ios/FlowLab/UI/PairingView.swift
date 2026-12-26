import SwiftUI

/// Join the CameraMCP hub: scan the QR code the Lab shows under Devices → Pair controller, or paste its link.
struct PairingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let isOnboarding: Bool
    @State private var link = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Join CameraMCP on a Mac").font(.title2.bold())
                        Text("The Mac running CameraMCP keeps the gimbal's Bluetooth link. This app joins it over Wi-Fi and stays connected.")
                            .font(.callout).foregroundStyle(Theme.muted)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("1 · Scan the QR code").font(.headline)
                        Text("On the Mac, open **Devices** in CameraMCP and click **Pair controller**.")
                            .font(.callout).foregroundStyle(Theme.muted)
                        QRScannerView { code in use(code) }
                            .frame(height: 260)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
                            .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.line))
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("2 · …or paste the link").font(.headline)
                        TextField("http://192.0.2.1:8360/?k=…", text: $link)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .font(.body.monospaced())
                            .padding(12)
                            .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.line))
                            .onSubmit { use(link) }
                        HStack {
                            Button("Connect") { use(link) }
                                .buttonStyle(PrimaryButtonStyle())
                                .disabled(link.trimmingCharacters(in: .whitespaces).isEmpty)
                            #if targetEnvironment(simulator)
                            Button("This Mac (Simulator)") { use("127.0.0.1:8360") }
                                .buttonStyle(ChipButtonStyle())
                            #endif
                        }
                        if let error { Text(error).font(.callout).foregroundStyle(Theme.danger) }
                    }
                }
                .padding(20)
            }
            .background(Theme.bg)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isOnboarding ? "Back" : "Cancel") { isOnboarding ? model.resetRole() : dismiss() }
                }
            }
        }
    }

    private func use(_ text: String) {
        guard let addr = HubAddress.parse(text) else {
            error = "That doesn't look like a CameraMCP link. It starts with http:// and ends with ?k=…"
            return
        }
        error = nil
        model.joinMac(addr)
        if !isOnboarding { dismiss() }
    }
}
