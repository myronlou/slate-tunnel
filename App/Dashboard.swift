import SwiftUI

struct Dashboard: View {
    @ObservedObject var model: VPNModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var editor: ServerEditor.Route?
    @State private var pendingDeletion: UUID?

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(spacing: 18) {
                    connectionPanel
                    if !model.profiles.isEmpty { servers }
                    if !model.supportsVPN {
                        #if SLATE_SCREENSHOTS && targetEnvironment(simulator)
                        Text("Simulator preview · No traffic is routed")
                            .font(TypeStyle.detail)
                            .foregroundStyle(Palette.muted)
                        #else
                        Text("Use a physical iPhone to connect.")
                            .font(TypeStyle.detail)
                            .foregroundStyle(Palette.muted)
                        #endif
                    }
                }
                .frame(maxWidth: 560)
                .padding(.horizontal, 20)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity)
            }
            .background(PageBackground())
        }
        .foregroundStyle(Palette.ink)
        .tint(Palette.link)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.status)
        .modifier(PrivacyCover())
        .sheet(item: $editor) { route in
            ServerEditor(route: route, save: model.save)
                .modifier(PrivacyCover())
                #if SLATE_SCREENSHOTS && targetEnvironment(simulator)
                .allowsHitTesting(false)
                #endif
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(24)
        }
        .alert("Connection details", isPresented: Binding(
            get: { model.issue != nil },
            set: { if !$0 { model.issue = nil } }
        )) {
            Button("OK", role: .cancel) { model.issue = nil }
        } message: {
            Text(model.issue ?? "")
        }
        .confirmationDialog(
            "Delete this server?",
            isPresented: Binding(
                get: { pendingDeletion != nil },
                set: { if !$0 { pendingDeletion = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDeletion
        ) { id in
            Button("Delete server", role: .destructive) {
                pendingDeletion = nil
                Task { await model.delete(id) }
            }
        }
        #if SLATE_SCREENSHOTS && targetEnvironment(simulator)
        .onAppear {
            editor = model.screenshotEditor
            pendingDeletion = model.screenshotDeletion?.id
        }
        #endif
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                brand.fixedSize()
                Spacer(minLength: 0)
                statusBadge.fixedSize()
            }
            VStack(alignment: .leading, spacing: 10) {
                brand
                statusBadge
            }
        }
        .frame(maxWidth: 560, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity)
        .background(Palette.header.ignoresSafeArea(edges: .top))
        .overlay(alignment: .bottom) { Rule() }
    }

    private var brand: some View {
        HStack(spacing: 11) {
            TunnelMark()
                .stroke(Palette.accent, style: StrokeStyle(lineWidth: 3.6, lineCap: .round))
                .frame(width: 31, height: 31)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("Slate Tunnel").font(TypeStyle.heading(21))
                Text("SHADOWSOCKS VPN").tracking(1.5)
                    .font(TypeStyle.eyebrow)
                    .foregroundStyle(Palette.muted)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var statusBadge: some View {
        let active = model.status == .connected
        let transit = model.status.isTransition
        let tint = active ? Palette.success : transit ? Palette.link : Palette.muted
        return HStack(spacing: 7) {
            Circle().fill(tint).frame(width: 7, height: 7)
            Text(model.status.title).font(TypeStyle.badge)
        }
        .foregroundStyle(tint)
        .padding(.vertical, 7)
        .padding(.horizontal, 11)
        .background(active ? Palette.successSurface : transit ? Palette.warm : Palette.line.opacity(0.6), in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("VPN \(model.status.title)")
    }

    private var connectionPanel: some View {
        VStack(spacing: 21) {
            TunnelDiagram(status: model.status, reduceMotion: reduceMotion)
            if model.status == .unknown {
                Text("Check VPN status in Settings or try again.")
                    .font(TypeStyle.strong)
                    .multilineTextAlignment(.center)
            } else if let profile = model.displayedProfile {
                summary(for: profile)
            } else if model.status != .disconnected {
                Text("Active server details are unavailable.")
                    .font(TypeStyle.strong)
                    .multilineTextAlignment(.center)
            } else if model.profilesAvailable {
                VStack(spacing: 9) {
                    Text("Add your first server")
                        .font(TypeStyle.heading(26, relativeTo: .title2))
                        .accessibilityAddTraits(.isHeader)
                    Text("Import a Shadowsocks link or enter the details from your server provider.")
                        .font(TypeStyle.body)
                        .foregroundStyle(Palette.muted)
                        .lineSpacing(2)
                }
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(model.working ? "Loading servers…" : "Servers unavailable")
                    .font(TypeStyle.strong)
            }
            primaryAction
            if model.status == .unknown, model.canStopUnverified {
                Button("Disconnect", action: model.disconnect)
                    .buttonStyle(ActionButtonStyle(secondary: true))
                    .disabled(model.working)
            }
            if model.status == .connected {
                Text("Tunnel active. Server access hasn’t been verified.")
                    .font(TypeStyle.detail)
                    .foregroundStyle(Palette.muted)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(20)
        .portalPanel()
    }

    private func summary(for profile: ServerProfile) -> some View {
        let active = model.status != .disconnected
        let label = active ? "Server" : "Selected server"
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                metric(label, profile.name).fixedSize().frame(maxWidth: .infinity)
                Palette.line.frame(width: 1, height: 38)
                metric("Cipher", profile.cipher.title).fixedSize().frame(maxWidth: .infinity)
            }
            VStack(spacing: 12) {
                metric(label, profile.name)
                Rule()
                metric("Cipher", profile.cipher.title)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(spacing: 5) {
            Text(title).font(TypeStyle.detail).foregroundStyle(Palette.muted)
            Text(value).font(TypeStyle.heading(18)).lineLimit(3)
        }
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .combine)
    }

    private var primaryTitle: String {
        switch model.status {
        case .unknown: "Retry"
        case .connected: "Disconnect"
        case .connecting, .reconnecting: "Cancel"
        case .disconnecting: "Disconnecting…"
        case .disconnected: !model.profilesAvailable ? "Retry" : model.selectedProfile == nil ? "Add server" : "Connect"
        }
    }

    private var showsConnectButtonEnabled: Bool {
        #if SLATE_SCREENSHOTS && targetEnvironment(simulator)
        true // Display the state of the button on an iPhone. The fixture ignores input.
        #else
        model.supportsVPN
        #endif
    }

    private var primaryAction: some View {
        let ready = model.status == .disconnected
        let retrying = model.status == .unknown || (ready && !model.profilesAvailable)
        let adding = ready && !retrying && model.selectedProfile == nil
        let disabled = model.working || model.status == .disconnecting
            || (ready && !retrying && !adding && !showsConnectButtonEnabled)
        return Button {
            switch model.status {
            case .unknown:
                Task { await model.refresh() }
            case .disconnected:
                if retrying {
                    Task { await model.refresh() }
                } else if adding {
                    editor = .add
                } else {
                    Task { await model.connect() }
                }
            case .connected, .connecting, .reconnecting:
                model.disconnect()
            case .disconnecting:
                break
            }
        } label: {
            HStack(spacing: 9) {
                if retrying {
                    Image(systemName: "arrow.clockwise").accessibilityHidden(true)
                } else if model.status != .disconnecting {
                    Image(systemName: adding ? "plus" : model.status.isTransition ? "xmark" : "power")
                        .font(.body.weight(.semibold))
                        .accessibilityHidden(true)
                }
                Text(primaryTitle)
            }
        }
        .buttonStyle(ActionButtonStyle(secondary: !ready && model.status != .unknown))
        .disabled(disabled)
    }

    private var servers: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Servers")
                    .font(TypeStyle.heading(21, relativeTo: .title3))
                    .accessibilityAddTraits(.isHeader)
                Text("\(model.profiles.count)")
                    .font(TypeStyle.badge)
                    .foregroundStyle(Palette.muted)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Palette.field, in: Capsule())
                Spacer(minLength: 4)
                if model.status == .disconnected {
                    Button {
                        editor = .add
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "plus").font(.subheadline.weight(.bold))
                            Text("Add").font(TypeStyle.strong)
                        }
                        .foregroundStyle(Palette.link)
                        .frame(minWidth: 56, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Add server")
                    .disabled(!model.canEditProfiles)
                }
            }
            .frame(minHeight: 44)
            .padding(.horizontal, 18)
            .padding(.vertical, 7)
            Rule()
            ForEach(model.profiles) { profile in
                if profile.id != model.profiles.first?.id {
                    Rule().padding(.horizontal, 18)
                }
                serverRow(profile)
            }
            if model.status != .disconnected {
                Rule()
                Text(model.status == .connected ? "Disconnect to change servers." : "Server selection is temporarily locked.")
                    .font(TypeStyle.detail)
                    .foregroundStyle(Palette.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
            }
        }
        .portalPanel()
    }

    private func serverRow(_ profile: ServerProfile) -> some View {
        let selected = model.displayedProfile?.id == profile.id
        let live = selected && model.status == .connected
        let label = HStack(spacing: 13) {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 21, weight: .medium))
                .foregroundStyle(live ? Palette.success : selected ? Palette.action : Palette.muted.opacity(0.55))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(profile.name).font(TypeStyle.strong).lineLimit(2)
                Text(profile.endpoint)
                    .font(TypeStyle.detail)
                    .foregroundStyle(Palette.muted)
                    .lineLimit(textSize.isAccessibilitySize ? 3 : 1)
                    .truncationMode(.middle)
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 14)
        .padding(.leading, 18)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isSelected] : [])

        return HStack(spacing: 0) {
            if model.status == .disconnected {
                Button { model.select(profile.id) } label: { label }
                    .buttonStyle(.plain)
                    .foregroundStyle(Palette.ink)
                    .disabled(!model.canEditProfiles)
                Menu {
                    Button("Edit server", systemImage: "pencil") { editor = .edit(profile) }
                    Button("Delete server", systemImage: "trash", role: .destructive) { pendingDeletion = profile.id }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Palette.muted)
                        .frame(width: 54, height: 52)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Options for \(profile.name)")
                .disabled(!model.canEditProfiles)
            } else {
                label.foregroundStyle(selected ? Palette.ink : Palette.muted)
            }
        }
        .padding(.trailing, model.status == .disconnected ? 0 : 18)
        .overlay(alignment: .leading) {
            if selected {
                Capsule().fill(live ? Palette.success : Palette.accent)
                    .frame(width: 4, height: 34)
                    .allowsHitTesting(false)
            }
        }
    }
}

// Sheets have their own presentation layer. Cover each layer before the
// system takes a background snapshot, without dismissing an in-progress edit.
private struct PrivacyCover: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        let covered = scenePhase != .active
        content
            .accessibilityHidden(covered)
            .allowsHitTesting(!covered)
            .overlay {
                if covered {
                    Palette.canvas.ignoresSafeArea()
                        .accessibilityHidden(true)
                        .transition(.identity)
                }
            }
            .animation(nil, value: covered)
    }
}

private struct TunnelDiagram: View {
    let status: VPNModel.Status
    let reduceMotion: Bool

    var body: some View {
        let active = status == .connected
        let color = active ? Palette.success : Palette.action
        HStack(spacing: 0) {
            endpoint("iphone")
            connectionLine
            ZStack {
                Circle().fill(active ? Palette.successSurface : Palette.warm)
                if status.isTransition && !reduceMotion {
                    ProgressView().tint(color).controlSize(.large)
                } else {
                    Image(systemName: active ? "lock.shield.fill" : status.isTransition ? "arrow.triangle.2.circlepath" : "shield")
                        .font(.system(size: 34, weight: .medium))
                        .foregroundStyle(color)
                }
            }
            .frame(width: 78, height: 78)
            connectionLine
            endpoint("server.rack")
        }
        .padding(.horizontal, 9)
        .padding(.top, 6)
        .accessibilityHidden(true)
    }

    private var connectionLine: some View {
        let active = status == .connected
        return GeometryReader { geometry in
            Path { line in
                line.move(to: CGPoint(x: 0, y: 0.75))
                line.addLine(to: CGPoint(x: geometry.size.width, y: 0.75))
            }
            .stroke(active ? Palette.success : Palette.muted.opacity(0.5),
                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: active ? [] : [3, 5]))
        }
        .frame(height: 1.5)
    }

    private func endpoint(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 21, weight: .medium))
            .foregroundStyle(Palette.ink)
            .frame(width: 46, height: 46)
            .background(Palette.field, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.line) }
    }
}
