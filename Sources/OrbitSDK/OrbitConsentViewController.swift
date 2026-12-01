#if canImport(UIKit) && !os(watchOS)
import UIKit

/// The consent notice as a UIKit screen (iOS 13+). Accept all, Reject all and Customise share one style; purpose
/// switches start off unless already granted. A first-time notice cannot be swiped away (no implied consent).
public final class OrbitConsentViewController: UIViewController {
    private let consent = Orbit.consent
    private let head = UIStackView(), stack = UIStackView(), foot = UIStackView(), container = UIStackView()
    private let topLine = UIView(), bottomLine = UIView()
    private var choose = false
    private var showEssential = false
    private var opened: Set<String> = []
    private var draft: [String: Bool] = [:]
    private var firstTime = true
    private var visibilitySubscription: OrbitSubscription?
    private var logoTried: URL?
    private static let logos = NSCache<NSURL, UIImage>()

    deinit { visibilitySubscription?.cancel() }
    private var handlers: [Handler] = [] // target-action keeps iOS 13 support (UIAction is iOS 14+)

    private final class Handler: NSObject {
        let f: () -> Void
        init(_ f: @escaping () -> Void) { self.f = f }
        @objc func fire() { f() }
    }

    private func on(_ c: UIControl, _ e: UIControl.Event, _ f: @escaping () -> Void) {
        let h = Handler(f)
        handlers.append(h)
        c.addTarget(h, action: #selector(Handler.fire), for: e)
    }

    /// Waits for the config, then presents the notice only if a choice is needed (first run or new notice version).
    public static func presentIfNeeded(from presenter: UIViewController) {
        var sub: OrbitSubscription?
        sub = Orbit.consent.onChange { [weak presenter] s in
            guard s.ready else { return }
            sub?.cancel()
            guard s.needsConsent else { return }
            DispatchQueue.main.async {
                guard Orbit.consent.needsConsent, let p = presenter, p.presentedViewController == nil else { return }
                p.present(OrbitConsentViewController(), animated: true)
            }
        }
        if Orbit.consent.snapshot().ready { sub?.cancel() }
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        firstTime = consent.needsConsent
        isModalInPresentation = firstTime
        draft = Dictionary(uniqueKeysWithValues: (consent.config?.optional ?? []).map { ($0.code, consent.isGranted($0.code)) })
        // Customise keeps the header and buttons fixed (head, foot) and scrolls only the list; the first screen scrolls whole.
        let scroll = UIScrollView()
        scroll.setContentHuggingPriority(UILayoutPriority(1), for: .vertical)
        scroll.setContentCompressionResistancePriority(UILayoutPriority(1), for: .vertical)
        for s in [head, stack, foot] { s.axis = .vertical; s.spacing = 12 }
        for s in [head, foot] {
            s.isLayoutMarginsRelativeArrangement = true
            s.layoutMargins = UIEdgeInsets(top: 16, left: 20, bottom: 12, right: 20)
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        container.axis = .vertical
        [head, topLine, scroll, bottomLine, foot].forEach(container.addArrangedSubview)
        for line in [topLine, bottomLine] {
            line.backgroundColor = .separator
            line.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale).isActive = true
        }
        container.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(container)
        let g = scroll.contentLayoutGuide
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            container.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: g.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: g.bottomAnchor, constant: -20),
            stack.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -20),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -40),
        ])
        if consent.canShowBanner { render() }
        visibilitySubscription = consent.onChange { [weak self] snapshot in
            guard !snapshot.canShowBanner else { return }
            DispatchQueue.main.async {
                guard let self, !self.consent.canShowBanner else { return }
                self.container.isHidden = true
                self.dismiss(animated: true)
            }
        }
    }

    // Layer border colours are static CGColors: rebuild so they follow light/dark changes.
    public override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if consent.canShowBanner, traitCollection.hasDifferentColorAppearance(comparedTo: previous) { render() }
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !consent.canShowBanner { dismiss(animated: animated) }
    }

    private func render() {
        for s in [head, stack, foot] { s.arrangedSubviews.forEach { $0.removeFromSuperview() } }
        handlers = []
        guard let cfg = consent.config else { return }
        let lang = consent.language
        let l = { (k: String) in cfg.label(lang, k) }
        view.semanticContentAttribute = lang == "ur" ? .forceRightToLeft : .forceLeftToRight
        [head, topLine, bottomLine, foot].forEach { $0.isHidden = !choose }
        stack.spacing = choose ? 4 : 12
        let top = choose ? head : stack
        let bottom = choose ? foot : stack

        header(cfg, lang, l).forEach(top.addArrangedSubview)
        // Same style and size for all three: rejecting is exactly as easy as accepting.
        let accept = button(l("acceptAll")) { [weak self] in self?.finish { c, _ in c.acceptAll() } }
        let reject = button(l("rejectAll")) { [weak self] in self?.finish { c, _ in c.rejectAll() } }
        if choose {
            purposes(cfg, lang, l).forEach(stack.addArrangedSubview)
            bottom.addArrangedSubview(row([button(l("save")) { [weak self] in self?.finish { $0.record($1) } }, accept, reject]))
        } else {
            bottom.addArrangedSubview(row([accept, reject, button(l("choose")) { [weak self] in self?.choose = true; self?.render() }]))
        }
        if !firstTime {
            bottom.addArrangedSubview(link(underlined(l("close"), .footnote, .secondaryLabel)) { [weak self] in self?.dismiss(animated: true) })
        }
        let caption = UIFont.preferredFont(forTextStyle: .caption2)
        let pw = NSMutableAttributedString(string: "Powered by ", attributes: [.font: caption, .foregroundColor: UIColor.secondaryLabel])
        pw.append(NSAttributedString(string: "JuriCloud", attributes: [.font: UIFont.systemFont(ofSize: caption.pointSize, weight: .semibold), .foregroundColor: UIColor.secondaryLabel]))
        bottom.addArrangedSubview(link(pw) { UIApplication.shared.open(URL(string: "https://prism.juricloud.co")!) })
    }

    /// Shield mark + organisation name + language menu, the summary, and the two links.
    private func header(_ cfg: NoticeConfig, _ lang: String, _ l: @escaping (String) -> String) -> [UIView] {
        let mark: UIImageView
        if let u = cfg.logoURL, let logo = Self.logos.object(forKey: u as NSURL) {
            mark = UIImageView(image: logo)
            mark.contentMode = .scaleAspectFit
            let k = min(28 / max(logo.size.height, 1), 120 / max(logo.size.width, 1))
            mark.widthAnchor.constraint(equalToConstant: logo.size.width * k).isActive = true
            mark.heightAnchor.constraint(equalToConstant: logo.size.height * k).isActive = true
        } else {
            mark = UIImageView(image: UIImage(systemName: "checkmark.shield", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)))
            mark.contentMode = .center
            mark.tintColor = cfg.brandRGB.map(Self.color) ?? .label
            mark.backgroundColor = .tertiarySystemFill
            mark.layer.cornerRadius = 10
            mark.widthAnchor.constraint(equalToConstant: 34).isActive = true
            mark.heightAnchor.constraint(equalToConstant: 34).isActive = true
            if let u = cfg.logoURL, logoTried != u {
                logoTried = u // once per screen: a failed logo keeps the shield
                URLSession.shared.dataTask(with: u) { [weak self] data, _, _ in
                    guard let data, let image = UIImage(data: data) else { return }
                    DispatchQueue.main.async {
                        Self.logos.setObject(image, forKey: u as NSURL)
                        self?.render()
                    }
                }.resume()
            }
        }
        let name: UIView
        if consent.noticeUpdated {
            let org = label(cfg.org.name, .footnote)
            org.textColor = .secondaryLabel
            let stack = UIStackView(arrangedSubviews: [org, label("Privacy notice updated", .headline)])
            stack.axis = .vertical
            stack.spacing = 2
            name = stack
        } else {
            name = label(cfg.org.name, .headline)
        }
        name.setContentHuggingPriority(.defaultLow - 1, for: .horizontal)
        let top = UIStackView(arrangedSubviews: [mark, name])
        top.spacing = 12
        top.alignment = .center
        if cfg.languages.count > 1 {
            let current = label(NoticeConfig.languageNames[lang] ?? lang, .footnote)
            current.font = .systemFont(ofSize: current.font.pointSize, weight: .medium)
            let chevron = UIImageView(image: UIImage(systemName: "chevron.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)))
            chevron.tintColor = .secondaryLabel
            let insets = UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 10)
            var menu: UIControl?
            if #available(iOS 14.0, *) {
                let b = UIButton(type: .custom)
                b.menu = UIMenu(title: l("language"), children: cfg.languages.map { code in
                    UIAction(title: NoticeConfig.languageNames[code] ?? code, state: code == lang ? .on : .off) { [weak self] _ in
                        self?.consent.language = code
                        self?.render()
                    }
                })
                b.showsMenuAsPrimaryAction = true
                menu = tappable([current, chevron], spacing: 6, insets, control: b) {}
            } else {
                menu = tappable([current, chevron], spacing: 6, insets) { [weak self] in
                    guard let self, let menu else { return }
                    let sheet = UIAlertController(title: l("language"), message: nil, preferredStyle: .actionSheet)
                    for code in cfg.languages {
                        sheet.addAction(UIAlertAction(title: NoticeConfig.languageNames[code] ?? code, style: .default) { [weak self] _ in
                            self?.consent.language = code
                            self?.render()
                        })
                    }
                    sheet.addAction(UIAlertAction(title: l("close"), style: .cancel))
                    sheet.popoverPresentationController?.sourceView = menu
                    sheet.popoverPresentationController?.sourceRect = menu.bounds
                    self.present(sheet, animated: true)
                }
            }
            if let menu {
                menu.accessibilityLabel = l("language")
                menu.accessibilityValue = current.text
                menu.layer.borderWidth = 1
                menu.layer.borderColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
                menu.layer.cornerRadius = 8
                menu.heightAnchor.constraint(equalToConstant: 32).isActive = true
                menu.setContentHuggingPriority(.required, for: .horizontal)
                menu.setContentCompressionResistancePriority(.required, for: .horizontal)
                top.addArrangedSubview(menu)
            }
        }
        let summary = label(consent.noticeUpdated ? "Review the updated notice and choose what you allow.\n\n" + cfg.summary(lang) : cfg.summary(lang), .subheadline)
        summary.textColor = .secondaryLabel
        let links = UIStackView()
        links.spacing = 18
        for (title, url) in [(l("readNotice"), cfg.noticeURL), (l("privacyCentre"), cfg.privacyCentreURL)] {
            guard let url else { continue }
            let b = link(underlined(title, .footnote, .label)) { UIApplication.shared.open(url) }
            b.contentHorizontalAlignment = .leading
            b.setContentHuggingPriority(.required, for: .horizontal)
            links.addArrangedSubview(b)
        }
        links.addArrangedSubview(UIView())
        return [top, summary, links]
    }

    /// Essential purposes in one collapsed "Always on" group; optional ones as compact rows with a switch.
    private func purposes(_ cfg: NoticeConfig, _ lang: String, _ l: @escaping (String) -> String) -> [UIView] {
        var out: [UIView] = []
        let essential = cfg.purposes.filter { $0.essential }
        if !essential.isEmpty {
            let always = label(l("alwaysOn"), .footnote)
            always.font = .systemFont(ofSize: always.font.pointSize, weight: .semibold)
            always.textColor = .secondaryLabel
            let count = label(String(essential.count), .caption2)
            count.font = .systemFont(ofSize: count.font.pointSize, weight: .semibold)
            count.textColor = .secondaryLabel
            count.textAlignment = .center
            count.backgroundColor = .systemBackground
            count.layer.cornerRadius = 9
            count.clipsToBounds = true
            count.heightAnchor.constraint(equalToConstant: 18).isActive = true
            count.widthAnchor.constraint(greaterThanOrEqualToConstant: 24).isActive = true
            let chevron = UIImageView(image: UIImage(systemName: showEssential ? "chevron.up" : "chevron.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)))
            chevron.tintColor = .secondaryLabel
            let toggle = tappable([always, count, UIView(), chevron], spacing: 8, UIEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)) { [weak self] in
                self?.showEssential.toggle()
                self?.render()
            }
            toggle.accessibilityLabel = "\(l("alwaysOn")) \(essential.count)"
            let group = UIStackView(arrangedSubviews: [toggle])
            group.axis = .vertical
            if showEssential {
                for p in essential {
                    let title = label(p.title(lang), .subheadline)
                    title.font = .systemFont(ofSize: title.font.pointSize, weight: .semibold)
                    let d = label(p.description(lang), .footnote)
                    d.textColor = .secondaryLabel
                    group.addArrangedSubview(padded([title, d], UIEdgeInsets(top: 6, left: 12, bottom: 8, right: 12)))
                }
            }
            out.append(box(group, filled: true))
        }
        for p in cfg.optional {
            let open = opened.contains(p.code)
            let chevron = UIImageView(image: UIImage(systemName: open ? "chevron.down" : "chevron.right", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold))?.imageFlippedForRightToLeftLayoutDirection())
            chevron.tintColor = .secondaryLabel
            chevron.setContentHuggingPriority(.required, for: .horizontal)
            let title = label(p.title(lang), .subheadline)
            title.font = .systemFont(ofSize: title.font.pointSize, weight: .medium)
            let expand = tappable([chevron, title], spacing: 10, UIEdgeInsets(top: 10, left: 12, bottom: 10, right: 0)) { [weak self] in
                guard let self else { return }
                if open { self.opened.remove(p.code) } else { self.opened.insert(p.code) }
                self.render()
            }
            expand.accessibilityLabel = p.title(lang)
            let sw = UISwitch()
            sw.isOn = draft[p.code] ?? false
            sw.onTintColor = Self.color(cfg.accentRGB(dark: traitCollection.userInterfaceStyle == .dark))
            sw.accessibilityLabel = p.title(lang)
            sw.setContentHuggingPriority(.required, for: .horizontal)
            on(sw, .valueChanged) { [weak self, weak sw] in self?.draft[p.code] = sw?.isOn ?? false }
            let line = UIStackView(arrangedSubviews: [expand, sw])
            line.spacing = 12
            line.alignment = .center
            line.isLayoutMarginsRelativeArrangement = true
            line.layoutMargins = UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 12)
            let row = UIStackView(arrangedSubviews: [line])
            row.axis = .vertical
            if open {
                let d = label(p.description(lang), .footnote)
                d.textColor = .secondaryLabel
                row.addArrangedSubview(padded([d], UIEdgeInsets(top: 0, left: 33, bottom: 10, right: 12)))
            }
            out.append(box(row, filled: open))
        }
        return out
    }

    private func finish(_ action: (OrbitConsent, [String: Bool]) -> Bool) {
        _ = action(consent, draft)
        dismiss(animated: true)
    }

    private func label(_ text: String, _ style: UIFont.TextStyle) -> UILabel {
        let v = UILabel()
        v.text = text
        v.font = .preferredFont(forTextStyle: style)
        v.adjustsFontForContentSizeCategory = true
        v.numberOfLines = 0
        return v
    }

    private func underlined(_ text: String, _ style: UIFont.TextStyle, _ color: UIColor) -> NSAttributedString {
        let font = UIFont.preferredFont(forTextStyle: style)
        return NSAttributedString(string: text, attributes: [
            .font: UIFont.systemFont(ofSize: font.pointSize, weight: .medium), .foregroundColor: color,
            .underlineStyle: NSUnderlineStyle.single.rawValue, .underlineColor: color.withAlphaComponent(0.45),
        ])
    }

    private func link(_ title: NSAttributedString, _ action: @escaping () -> Void) -> UIButton {
        let b = UIButton(type: .system)
        b.setAttributedTitle(title, for: .normal)
        b.titleLabel?.numberOfLines = 0
        on(b, .touchUpInside, action)
        return b
    }

    /// A row of views that acts as one button (UIButton cannot lay out a label and a chevron this freely on iOS 13).
    private func tappable(_ views: [UIView], spacing: CGFloat, _ insets: UIEdgeInsets, control c: UIControl = UIControl(), _ action: @escaping () -> Void) -> UIControl {
        let s = UIStackView(arrangedSubviews: views)
        s.spacing = spacing
        s.alignment = .center
        s.isUserInteractionEnabled = false
        c.layoutMargins = insets
        s.translatesAutoresizingMaskIntoConstraints = false
        c.addSubview(s)
        let m = c.layoutMarginsGuide
        NSLayoutConstraint.activate([
            s.topAnchor.constraint(equalTo: m.topAnchor), s.bottomAnchor.constraint(equalTo: m.bottomAnchor),
            s.leadingAnchor.constraint(equalTo: m.leadingAnchor), s.trailingAnchor.constraint(equalTo: m.trailingAnchor),
        ])
        c.isAccessibilityElement = true
        c.accessibilityTraits = .button
        on(c, .touchUpInside, action)
        return c
    }

    private func padded(_ views: [UIView], _ insets: UIEdgeInsets) -> UIStackView {
        let s = UIStackView(arrangedSubviews: views)
        s.axis = .vertical
        s.spacing = 2
        s.isLayoutMarginsRelativeArrangement = true
        s.layoutMargins = insets
        return s
    }

    /// UIStackView draws no background before iOS 14, so tinted rows sit in a plain view.
    private func box(_ content: UIView, filled: Bool) -> UIView {
        let v = UIView()
        v.backgroundColor = filled ? .tertiarySystemFill : .clear
        v.layer.cornerRadius = 10
        content.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: v.topAnchor), content.bottomAnchor.constraint(equalTo: v.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: v.leadingAnchor), content.trailingAnchor.constraint(equalTo: v.trailingAnchor),
        ])
        return v
    }

    private func row(_ buttons: [UIButton]) -> UIStackView {
        let s = UIStackView(arrangedSubviews: buttons)
        s.distribution = .fillEqually
        s.spacing = 6
        return s
    }

    private func button(_ title: String, _ action: @escaping () -> Void) -> UIButton {
        let cfg = consent.config
        let dark = traitCollection.userInterfaceStyle == .dark
        let fill = cfg?.accentRGB(dark: dark) ?? [0x1f / 255.0, 0x29 / 255.0, 0x37 / 255.0]
        // A brand colour may sit close to the dark background: outline it so the button edge stays visible.
        let border = dark && cfg?.brandRGB != nil ? UIColor(white: 1, alpha: 0.45) : UIColor(white: 0, alpha: 0.28)
        let b = PrimaryButton(fill: Self.color(fill), border: border)
        b.setTitle(title, for: .normal)
        b.setTitleColor(NoticeConfig.darkText(on: fill) ? UIColor(white: 17 / 255.0, alpha: 1) : .white, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: UIFont.preferredFont(forTextStyle: .subheadline).pointSize, weight: .semibold)
        b.titleLabel?.numberOfLines = 2
        b.titleLabel?.textAlignment = .center
        b.titleLabel?.lineBreakMode = .byTruncatingTail
        b.titleLabel?.adjustsFontSizeToFitWidth = true
        b.titleLabel?.minimumScaleFactor = 0.85
        b.contentEdgeInsets = UIEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        on(b, .touchUpInside, action)
        return b
    }

    private static func color(_ rgb: [Double]) -> UIColor { UIColor(red: CGFloat(rgb[0]), green: CGFloat(rgb[1]), blue: CGFloat(rgb[2]), alpha: 1) }
}

/// Accent fill with a light top-to-bottom sheen, a thin darker border and a soft shadow; slightly darker when pressed.
private final class PrimaryButton: UIButton {
    private let fill: UIColor, pressed: UIColor
    private let sheen = CAGradientLayer()

    init(fill: UIColor, border: UIColor) {
        self.fill = fill
        var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0
        fill.getHue(&h, saturation: &s, brightness: &v, alpha: nil)
        pressed = UIColor(hue: h, saturation: s, brightness: v * 0.92, alpha: 1)
        super.init(frame: .zero)
        backgroundColor = fill
        layer.cornerRadius = 9
        layer.borderWidth = 1
        layer.borderColor = border.cgColor
        layer.shadowColor = UIColor(red: 16 / 255.0, green: 24 / 255.0, blue: 40 / 255.0, alpha: 1).cgColor
        layer.shadowOpacity = 0.18
        layer.shadowRadius = 3
        layer.shadowOffset = CGSize(width: 0, height: 2)
        sheen.colors = [UIColor(white: 1, alpha: 0.13).cgColor, UIColor(white: 1, alpha: 0).cgColor]
        sheen.locations = [0, 0.55]
        sheen.cornerRadius = 9
        layer.insertSublayer(sheen, at: 0)
    }

    required init?(coder: NSCoder) { return nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        sheen.frame = bounds
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: 9).cgPath
    }

    override var isHighlighted: Bool { didSet { backgroundColor = isHighlighted ? pressed : fill } }
}
#endif
