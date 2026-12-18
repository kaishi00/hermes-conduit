import SwiftUI
import UniformTypeIdentifiers

/// The client certificate (mTLS) chosen for one server, after the extra
/// headers' editor: shared by the login card and the Connection settings.
/// Choosing a file and giving its password keeps it at once; Remove takes
/// it off. Conduit for desktop has the same under Proxy sign-in.
struct ClientCertificateSheet: View {
    @Environment(\.dismiss) private var dismiss
    let serverURL: String
    let store: ClientCertificateStore
    /// After a change, so the caller can redraw what it shows.
    let onChange: () -> Void

    @State private var summary: ClientCertificateSummary?
    @State private var choosing = false
    @State private var pendingFile: Data?
    @State private var password = ""
    @State private var problem: String?
    @State private var confirmingRemove = false
    @State private var reading = false

    init(serverURL: String, store: ClientCertificateStore = .shared, onChange: @escaping () -> Void = {}) {
        self.serverURL = serverURL
        self.store = store
        self.onChange = onChange
        _summary = State(initialValue: store.summary(forServerURL: serverURL))
    }

    private var origin: String? { CustomHeaderPolicy.origin(forServerURL: serverURL) }

    var body: some View {
        NavigationStack {
            SettingsDetailContainer {
                SettingsCard {
                    Text(AppLocalization.string("For a proxy that asks for a client certificate (mTLS). Conduit presents it only to this address, over HTTPS, and keeps it in Keychain."))
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                    if let origin {
                        Text(verbatim: origin)
                            .scaledFont(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                    } else {
                        Text(AppLocalization.string("A client certificate is only presented over HTTPS. Enter an https:// server address first.", table: .connection))
                            .scaledFont(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
                if let summary {
                    SettingsCard {
                        ClientCertificateSummaryView(summary: summary)
                        Button(role: .destructive) { confirmingRemove = true } label: {
                            Label(AppLocalization.string("Remove certificate", table: .connection), systemImage: "trash")
                                .scaledFont(.subheadline.weight(.medium))
                                .foregroundStyle(.red)
                        }
                        .buttonStyle(.plain)
                        // Not while another file opens: its result would bring a removed card back.
                        .disabled(reading)
                        .accessibilityIdentifier("client-certificate.remove")
                    }
                }
                if pendingFile != nil {
                    SettingsCard {
                        SecureField(AppLocalization.string("Certificate password", table: .connection), text: $password)
                            .textFieldStyle(.roundedBorder)
                            .textContentType(.password)
                            .submitLabel(.done)
                            .onSubmit(open)
                            .accessibilityIdentifier("client-certificate.password")
                        Button(AppLocalization.string("Open")) { open() }
                            .buttonStyle(.settingsPrimary)
                            .disabled(reading)
                            .accessibilityIdentifier("client-certificate.open")
                    }
                }
                if let problem {
                    Text(problem)
                        .scaledFont(.footnote)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 16)
                        .accessibilityIdentifier("client-certificate.problem")
                }
                Button {
                    choosing = true
                } label: {
                    Label(
                        summary == nil
                            ? AppLocalization.string("Choose Certificate…")
                            : AppLocalization.string("Choose Another…", table: .connection),
                        systemImage: "doc.badge.plus"
                    )
                }
                .buttonStyle(.settings)
                .padding(.horizontal, 16)
                .disabled(origin == nil || reading)
                .accessibilityIdentifier("client-certificate.choose")
            }
            .navigationTitle(AppLocalization.string("Client certificate"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalization.string("Done")) { dismiss() }
                }
            }
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.pkcs12, .data]) { result in
                guard case .success(let url) = result else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                // Certificates are small: anything past 1 MB isn't one, so a
                // video picked by mistake is turned away before it is read.
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                guard size <= 1_000_000,
                      let handle = try? FileHandle(forReadingFrom: url),
                      let data = try? handle.read(upToCount: 1_000_001), data.count <= 1_000_000 else {
                    problem = ClientCertificateIssue.unreadable.message
                    return
                }
                password = ""
                read(data, password: "")
            }
            .confirmationDialog(
                AppLocalization.string("Remove this certificate?", table: .connection),
                isPresented: $confirmingRemove,
                titleVisibility: .visible
            ) {
                Button(AppLocalization.string("Remove certificate", table: .connection), role: .destructive) {
                    guard store.setCertificate(nil, forServerURL: serverURL) else {
                        problem = AppLocalization.string("Conduit couldn’t keep this certificate in Keychain. Try again.", table: .connection)
                        return
                    }
                    summary = nil
                    onChange()
                }
            } message: {
                Text(AppLocalization.string("A proxy that asks for it will turn Conduit away until you choose one again.", table: .connection))
            }
        }
    }

    private func open() {
        // An empty password is a retry too: a file that opens without one, after the Keychain refused it.
        guard let pendingFile else { return }
        read(pendingFile, password: password)
    }

    /// Opening a PKCS #12 file is a key derivation: it runs off the main thread.
    private func read(_ data: Data, password: String) {
        guard !reading else { return }
        reading = true
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                ClientCertificateReader.read(pkcs12: data, password: password)
            }.value
            reading = false
            apply(result, data: data)
        }
    }

    private func apply(_ result: Result<StoredClientCertificate, ClientCertificateIssue>, data: Data) {
        switch result {
        case .success(let certificate):
            guard store.setCertificate(certificate, forServerURL: serverURL) else {
                problem = AppLocalization.string("Conduit couldn’t keep this certificate in Keychain. Try again.", table: .connection)
                // Open tries again without choosing the file again.
                pendingFile = data
                return
            }
            summary = certificate.summary
            pendingFile = nil
            self.password = ""
            problem = nil
            onChange()
        case .failure(let issue):
            if case .wrongPassword(let tried) = issue {
                pendingFile = data
                // The first ask isn't a mistake: the field says what it wants.
                problem = tried ? issue.message : nil
            } else {
                pendingFile = nil
                problem = issue.message
            }
        }
    }
}

/// Who a certificate names, who issued it and until when.
struct ClientCertificateSummaryView: View {
    let summary: ClientCertificateSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: summary.subject)
                .scaledFont(.body.weight(.semibold))
            if !summary.issuer.isEmpty {
                Text(AppLocalization.string("Issued by \(summary.issuer)", table: .connection))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let expires = summary.expires {
                let date = expires.formatted(date: .long, time: .omitted)
                Text(summary.isExpired
                    ? AppLocalization.string("Expired \(date)", table: .connection)
                    : AppLocalization.string("Expires \(date)", table: .connection))
                    .scaledFont(.footnote)
                    .foregroundStyle(summary.isExpired ? .orange : .secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("client-certificate.summary")
    }
}
