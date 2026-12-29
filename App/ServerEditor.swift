import SwiftUI

struct ServerEditor: View {
    enum Route: Identifiable {
        case add, edit(ServerProfile)

        var id: String {
            switch self {
            case .add: "add"
            case .edit(let profile): profile.id.uuidString
            }
        }
    }

    private enum Mode: String, CaseIterable {
        case link = "Import link"
        case manual = "Enter details"
    }

    private enum Field { case link, name, host, port, password }

    let route: Route
    let save: (ServerProfile) throws -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize
    @FocusState private var focus: Field?
    @State private var mode: Mode
    @State private var link = ""
    @State private var name: String
    @State private var host: String
    @State private var port: String
    @State private var cipher: ShadowsocksCipher
    @State private var password: String
    @State private var validation: String?

    init(route: Route, save: @escaping (ServerProfile) throws -> Void) {
        self.route = route
        self.save = save
        switch route {
        case .add:
            _mode = State(initialValue: .link)
            _name = State(initialValue: "")
            _host = State(initialValue: "")
            _port = State(initialValue: "")
            _cipher = State(initialValue: .chacha20)
            _password = State(initialValue: "")
            #if SLATE_SCREENSHOTS && targetEnvironment(simulator)
            let scene = ProcessInfo.processInfo.environment["SLATE_SCREEN"]
            if scene == "manual" { _mode = State(initialValue: .manual) }
            if scene == "invalid" {
                _link = State(initialValue: "invalid")
                _validation = State(initialValue: ProfileError.invalidLink.localizedDescription)
            }
            #endif
        case .edit(let profile):
            _mode = State(initialValue: .manual)
            _name = State(initialValue: profile.name)
            _host = State(initialValue: profile.host)
            _port = State(initialValue: String(profile.port))
            _cipher = State(initialValue: profile.cipher)
            _password = State(initialValue: profile.password)
        }
    }

    private var adding: Bool {
        if case .add = route { return true }
        return false
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text(adding ? "Add server" : "Edit server")
                        .font(TypeStyle.heading(30, relativeTo: .title))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.semibold))
                            .frame(width: 36, height: 36)
                            .background(Palette.card, in: Circle())
                            .overlay { Circle().strokeBorder(Palette.line) }
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cancel")
                }
                if adding { modeControl }
                VStack(alignment: .leading, spacing: 18) {
                    if mode == .link { importFields } else { manualFields }
                    if let validation {
                        Label(validation, systemImage: "exclamationmark.circle")
                            .foregroundStyle(Palette.danger)
                            .font(TypeStyle.badge)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel("Error. \(validation)")
                    }
                    Button(adding ? "Save server" : "Save changes", action: submit)
                        .buttonStyle(ActionButtonStyle())
                        .padding(.top, 3)
                }
                .padding(18)
                .portalPanel()
                Label("Saved in your iPhone’s Keychain.", systemImage: "lock")
                    .font(TypeStyle.detail)
                    .foregroundStyle(Palette.muted)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: 560)
            .padding(.horizontal, 20)
            .padding(.top, 22)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(PageBackground())
        .foregroundStyle(Palette.ink)
        .tint(Palette.link)
        .onChange(of: focus) { _, next in
            if next != nil { validation = nil }
        }
        .onDisappear {
            link = ""
            password = ""
        }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { focus = nil }
            }
        }
    }

    private var modeControl: some View {
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 4))
            : AnyLayout(HStackLayout(spacing: 4))
        return layout {
            ForEach(Mode.allCases, id: \.self) { option in
                Button {
                    focus = nil
                    validation = nil
                    mode = option
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: option == .link ? "link" : "square.and.pencil")
                            .font(.subheadline.weight(.semibold))
                        Text(option.rawValue).font(TypeStyle.label)
                    }
                    .foregroundStyle(mode == option ? Palette.link : Palette.muted)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(mode == option ? Palette.card : .clear, in: RoundedRectangle(cornerRadius: 11))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(mode == option ? [.isSelected] : [])
            }
        }
        .padding(4)
        .background(Palette.line.opacity(0.75), in: RoundedRectangle(cornerRadius: 15))
    }

    // Keyboard paste and PasteButton must follow the same policy. Reject an
    // oversized replacement completely so Save cannot submit an older secret.
    private func secret(_ value: Binding<String>, limit: Int, label: String) -> Binding<String> {
        Binding(get: { value.wrappedValue }, set: { replacement in
            guard replacement.utf8.count <= limit else {
                value.wrappedValue = ""
                validation = "\(label) is too long. The field has been cleared."
                return
            }
            value.wrappedValue = replacement
            validation = nil
        })
    }

    private var importFields: some View {
        let key = secret($link, limit: ShadowsocksLink.maxLinkBytes, label: "Access key")
        return VStack(alignment: .leading, spacing: 12) {
            Text("Access key").font(TypeStyle.strong)
            HStack(spacing: 8) {
                SecureField("ss://", text: key, prompt: Text("ss://").foregroundColor(Palette.muted))
                    .focused($focus, equals: .link)
                    .font(TypeStyle.body)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .privacySensitive()
                    .accessibilityLabel("Shadowsocks access key")
                    .submitLabel(.done)
                    .onSubmit(submit)
                PasteButton(payloadType: String.self) { items in
                    guard mode == .link else { return }
                    focus = nil
                    key.wrappedValue = items.first ?? ""
                }
                .labelStyle(.titleAndIcon)
                .buttonBorderShape(.roundedRectangle(radius: 9))
                .controlSize(.small)
                .tint(Palette.link)
                .fixedSize()
                .accessibilityLabel("Paste access key")
            }
            .editorField(focused: focus == .link)
            Text("Paste a static Shadowsocks link or an Outline access key from your provider.")
                .font(TypeStyle.detail)
                .foregroundStyle(Palette.muted)
                .fixedSize(horizontal: false, vertical: true)
                .lineSpacing(2)
        }
    }

    @ViewBuilder
    private var manualFields: some View {
        field("Server name", .name, optional: true) {
            TextField("e.g. Toronto", text: $name, prompt: Text("e.g. Toronto").foregroundColor(Palette.muted))
                .submitLabel(.next).onSubmit { focus = .host }
        }
        field("Hostname or IP address", .host) {
            TextField("vpn.example.com", text: $host, prompt: Text("vpn.example.com").foregroundColor(Palette.muted))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .submitLabel(.next).onSubmit { focus = .port }
        }
        field("Port", .port) {
            TextField("8388", text: $port, prompt: Text("8388").foregroundColor(Palette.muted)).keyboardType(.numberPad)
        }
        VStack(alignment: .leading, spacing: 7) {
            Text("Cipher").font(TypeStyle.label)
            Menu {
                Picker("Cipher", selection: $cipher) {
                    ForEach(ShadowsocksCipher.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
            } label: {
                HStack {
                    Text(cipher.title).font(TypeStyle.body)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Palette.muted)
                }
                .multilineTextAlignment(.leading)
                .editorField(focused: false)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cipher")
            .accessibilityValue(cipher.title)
        }
        field("Password", .password) {
            SecureField("Server password", text: secret($password, limit: ServerProfile.maxPasswordBytes, label: "Password"),
                        prompt: Text("Server password").foregroundColor(Palette.muted))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .privacySensitive()
                .submitLabel(.done)
                .onSubmit(submit)
        }
    }

    private func field<Content: View>(_ title: String, _ id: Field, optional: Bool = false,
                                      @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(TypeStyle.label)
                if optional {
                    Text("Optional").font(TypeStyle.detail).foregroundStyle(Palette.muted)
                }
            }
            content()
                .accessibilityLabel(optional ? "\(title), optional" : title)
                .focused($focus, equals: id)
                .font(TypeStyle.body)
                .editorField(focused: focus == id)
        }
    }

    private func submit() {
        focus = nil
        do {
            if mode == .link {
                try save(ShadowsocksLink.parse(link))
            } else {
                let id: UUID
                if case .edit(let profile) = route {
                    id = profile.id
                } else {
                    id = UUID()
                }
                try save(ServerProfile(id: id, name: name, host: host, port: port, cipher: cipher, password: password))
            }
            dismiss()
        } catch let error as ProfileError {
            validation = error.localizedDescription
        } catch let error as TunnelFailure {
            validation = error.message
        } catch {
            validation = ProfileKeychain.message(for: error) ?? "Could not save the server. Please try again."
        }
    }
}

private extension View {
    func editorField(focused: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return padding(.horizontal, 13)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .background(focused ? Palette.card : Palette.field, in: shape)
            .overlay { shape.strokeBorder(focused ? Palette.accent : Palette.line).allowsHitTesting(false) }
    }
}
