#if canImport(SwiftUI) && canImport(Combine)
import Combine
import SwiftUI

@available(iOS 15.0, macOS 12.0, *)
final class BannerModel: ObservableObject {
    @Published var snapshot: ConsentSnapshot
    private var bag: AnyCancellable?
    init(_ consent: OrbitConsent) {
        snapshot = consent.snapshot()
        bag = consent.publisher.receive(on: DispatchQueue.main).sink { [weak self] in self?.snapshot = $0 }
    }
}

/// The consent notice as a SwiftUI card. With `forceOpen` false (default) it appears only when a choice is needed
/// (first run, or a new notice version) and hides once the person chooses. Pass `forceOpen: true` with `onClose` to
/// re-open it from a "Privacy choices" setting. Accept all, Reject all and Customise have equal weight.
@available(iOS 15.0, macOS 12.0, *)
public struct OrbitConsentBanner: View {
    @StateObject private var model = BannerModel(Orbit.consent)
    @State private var choose = false
    @State private var draft: [String: Bool] = [:]
    @State private var lang = Orbit.consent.language
    @State private var showEssential = false
    @State private var opened: Set<String> = []
    @Environment(\.colorScheme) private var scheme
    private let forceOpen: Bool
    private let onClose: () -> Void

    public init(forceOpen: Bool = false, onClose: @escaping () -> Void = {}) {
        self.forceOpen = forceOpen
        self.onClose = onClose
    }

    public var body: some View {
        let consent = Orbit.consent
        if let cfg = consent.config, model.snapshot.canShowBanner, model.snapshot.needsConsent || forceOpen {
            let first = model.snapshot.needsConsent
            let l = { (k: String) in cfg.label(lang, k) }
            Group {
                if choose {
                    // Customise: header and buttons stay put, only the purpose list scrolls.
                    VStack(spacing: 0) {
                        header(cfg, l).padding()
                        Divider()
                        ScrollView { purposes(cfg, l).padding(.horizontal, 12).padding(.vertical, 10) }
                        Divider()
                        footer(first, l) {
                            equal(l("save")) { done { consent.record(draft) } }
                            equal(l("acceptAll")) { done { consent.acceptAll() } }
                            equal(l("rejectAll")) { done { consent.rejectAll() } }
                        }
                        .padding()
                    }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            header(cfg, l)
                            // Same style and size for all three: rejecting is exactly as easy as accepting.
                            footer(first, l) {
                                equal(l("acceptAll")) { done { consent.acceptAll() } }
                                equal(l("rejectAll")) { done { consent.rejectAll() } }
                                equal(l("choose")) {
                                    draft = Dictionary(uniqueKeysWithValues: cfg.optional.map { ($0.code, consent.isGranted($0.code)) })
                                    choose = true
                                }
                            }
                        }
                        .padding()
                    }
                }
            }
            .environment(\.layoutDirection, lang == "ur" ? .rightToLeft : .leftToRight)
            .onChange(of: lang) { consent.language = $0 }
            .onChange(of: consent.principalId) { _ in choose = false; draft = [:] }
            .onDisappear { choose = false; draft = [:] }
        }
    }

    private func header(_ cfg: NoticeConfig, _ l: @escaping (String) -> String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            let updated = Orbit.consent.noticeUpdated
            HStack(spacing: 12) {
                Group {
                    if let u = cfg.logoURL {
                        // URLSession.shared's URLCache keeps the logo in memory between renders.
                        AsyncImage(url: u) { phase in
                            if let image = phase.image { image.resizable().scaledToFit().frame(maxWidth: 120, maxHeight: 28) } else { shield(cfg) }
                        }
                    } else {
                        shield(cfg)
                    }
                }
                .accessibilityHidden(true)
                if updated {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(cfg.org.name).font(.footnote).foregroundColor(.secondary)
                        Text("Privacy notice updated").font(.headline)
                    }
                } else {
                    Text(cfg.org.name).font(.headline)
                }
                Spacer(minLength: 0)
                if cfg.languages.count > 1 {
                    Menu {
                        Picker(l("language"), selection: $lang) {
                            ForEach(cfg.languages, id: \.self) { Text(NoticeConfig.languageNames[$0] ?? $0).tag($0) }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(NoticeConfig.languageNames[lang] ?? lang).font(.footnote.weight(.medium)).foregroundColor(.primary)
                            Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold)).foregroundColor(.secondary)
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 32)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.35), lineWidth: 1))
                    }
                    .fixedSize()
                    .accessibilityLabel(l("language"))
                }
            }
            Text(updated ? "Review the updated notice and choose what you allow.\n\n" + cfg.summary(lang) : cfg.summary(lang)).font(.subheadline).foregroundColor(.secondary)
            HStack(spacing: 18) {
                if let u = cfg.noticeURL { Link(destination: u) { underlined(l("readNotice")) } }
                if let u = cfg.privacyCentreURL { Link(destination: u) { underlined(l("privacyCentre")) } }
            }
        }
    }

    private func shield(_ cfg: NoticeConfig) -> some View {
        Image(systemName: "checkmark.shield")
            .font(.system(size: 17, weight: .medium))
            .foregroundColor(cfg.brandRGB.map(Self.color) ?? .primary)
            .frame(width: 34, height: 34)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.08)))
    }

    private func underlined(_ s: String) -> some View {
        Text(s).font(.footnote.weight(.medium)).underline().foregroundColor(.primary)
    }

    private func purposes(_ cfg: NoticeConfig, _ l: @escaping (String) -> String) -> some View {
        let essential = cfg.purposes.filter { $0.essential }
        return VStack(alignment: .leading, spacing: 2) {
            if !essential.isEmpty {
                // Essential purposes need no choice, so they sit together in one quiet group.
                VStack(alignment: .leading, spacing: 0) {
                    Button { withAnimation(.easeOut(duration: 0.15)) { showEssential.toggle() } } label: {
                        HStack(spacing: 8) {
                            Text(l("alwaysOn")).font(.footnote.weight(.semibold)).foregroundColor(.secondary)
                            Text(String(essential.count)).font(.caption2.weight(.semibold)).foregroundColor(.secondary)
                                .padding(.horizontal, 8).padding(.vertical, 1).background(Capsule().fill(Color.primary.opacity(0.06)))
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.down").font(.system(size: 12, weight: .semibold)).foregroundColor(.secondary)
                                .rotationEffect(.degrees(showEssential ? 180 : 0))
                        }
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if showEssential {
                        ForEach(essential, id: \.code) { p in
                            VStack(alignment: .leading, spacing: 2) {
                                Divider()
                                Text(p.title(lang)).font(.subheadline.weight(.semibold)).padding(.top, 6)
                                Text(p.description(lang)).font(.footnote).foregroundColor(.secondary)
                            }
                            .padding(.horizontal, 12).padding(.bottom, 8)
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
                .padding(.bottom, 8)
            }
            ForEach(cfg.optional, id: \.code) { p in
                let open = opened.contains(p.code)
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 12) {
                        Button {
                            withAnimation(.easeOut(duration: 0.15)) { if open { opened.remove(p.code) } else { opened.insert(p.code) } }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "chevron.forward").font(.system(size: 11, weight: .semibold)).foregroundColor(.secondary)
                                    .rotationEffect(.degrees(open ? 90 : 0))
                                Text(p.title(lang)).font(.subheadline.weight(.medium)).multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 10).padding(.leading, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Toggle(p.title(lang), isOn: Binding(get: { draft[p.code] ?? false }, set: { draft[p.code] = $0 }))
                            .labelsHidden()
                            .tint(Self.color(cfg.accentRGB(dark: scheme == .dark)))
                    }
                    .padding(.trailing, 12)
                    if open {
                        Text(p.description(lang)).font(.footnote).foregroundColor(.secondary)
                            .padding(.leading, 33).padding(.trailing, 12).padding(.bottom, 10)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(open ? 0.05 : 0)))
            }
        }
    }

    /// The three equal buttons in one row, the Close link for a re-opened notice, and the Powered by line.
    private func footer<B: View>(_ first: Bool, _ l: (String) -> String, @ViewBuilder _ buttons: () -> B) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) { buttons() }.fixedSize(horizontal: false, vertical: true) // equal heights when a label wraps
            if !first {
                Button { choose = false; onClose() } label: { Text(l("close")).font(.footnote).underline().foregroundColor(.secondary) }
                    .buttonStyle(.plain)
            }
            Link(destination: URL(string: "https://prism.juricloud.co")!) {
                (Text("Powered by ") + Text("JuriCloud").fontWeight(.semibold)).font(.caption2).foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func done(_ action: () -> Void) { action(); choose = false; onClose() }

    private func equal(_ title: String, _ action: @escaping () -> Void) -> some View {
        let cfg = Orbit.consent.config
        let dark = scheme == .dark
        let fill = cfg?.accentRGB(dark: dark) ?? [0x1f / 255.0, 0x29 / 255.0, 0x37 / 255.0]
        // A brand colour may sit close to the dark background: outline it so the button edge stays visible.
        let border = dark && cfg?.brandRGB != nil ? Color.white.opacity(0.45) : Color.black.opacity(0.28)
        return Button(action: action) { Text(title) }
            .buttonStyle(PrimaryStyle(fill: Self.color(fill), text: NoticeConfig.darkText(on: fill) ? Self.color([17 / 255.0, 17 / 255.0, 17 / 255.0]) : .white, border: border))
    }

    static func color(_ rgb: [Double]) -> Color { Color(red: rgb[0], green: rgb[1], blue: rgb[2]) }
}

/// Accent fill with a light top-to-bottom sheen, a thin darker border and a soft shadow; slightly darker when pressed.
@available(iOS 15.0, macOS 12.0, *)
private struct PrimaryStyle: ButtonStyle {
    let fill: Color, text: Color, border: Color
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9)
        return configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundColor(text)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .minimumScaleFactor(0.85)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: 44, maxHeight: .infinity)
            .background(
                shape.fill(LinearGradient(colors: [.white.opacity(0.13), .white.opacity(0)], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.55)))
                    .background(shape.fill(fill))
            )
            .overlay(shape.stroke(border, lineWidth: 1))
            .brightness(configuration.isPressed ? -0.04 : 0)
            .shadow(color: Color(red: 16 / 255.0, green: 24 / 255.0, blue: 40 / 255.0).opacity(0.18), radius: 3, x: 0, y: 2)
            .contentShape(shape)
    }
}
#endif
