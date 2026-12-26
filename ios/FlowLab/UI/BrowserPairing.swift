import SwiftUI

struct BrowserPairing: View {
    let onPair: (BrowserInvite) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var invite: BrowserInvite?
    @State private var invalid: String?
    @State private var pasted = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let invite {
                        Label("Allow this browser to connect?", systemImage: "display").font(.headline)
                        Text(AddOns.anyGimbalOn
                             ? "The browser will see live video, change camera settings, take photos, record video and move the gimbal. Only approve a code you opened yourself."
                             : "The browser will see live video, change camera settings, take photos and record video. Only approve a code you opened yourself.")
                        Text("Pairing via \(invite.host)").font(.footnote.monospaced()).foregroundStyle(Theme.muted)
                        Button("Allow and return to camera") { onPair(invite); dismiss() }
                            .buttonStyle(PrimaryButtonStyle())
                    } else if let invalid {
                        Text(invalid)
                        Button("Scan again") { self.invalid = nil }.buttonStyle(SecondaryButtonStyle())
                    } else {
                        Text("Open CameraMCP on your laptop and select **Connect iPhone**. Scan the code on that screen.")
                        QRScannerView { scan($0) }
                            .frame(height: 280)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
                        SecureField("Or paste the pairing code", text: $pasted)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { scan(pasted) }
                        Button("Check code") { scan(pasted) }.buttonStyle(SecondaryButtonStyle()).disabled(pasted.isEmpty)
                    }
                }.padding(20)
            }
            .navigationTitle("Pair browser")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }

    private func scan(_ code: String) {
        invite = BrowserInvite(code)
        if invite != nil {
            invalid = nil
        } else if let host = BrowserInvite.namedHost(code) {
            invalid = "This code pairs through \(host), which this version of CameraMCP doesn’t recognise. Open the local studio or use the pairing server configured for this build."
        } else {
            invalid = "That code isn’t a CameraMCP browser invitation."
        }
        pasted = ""
    }
}
