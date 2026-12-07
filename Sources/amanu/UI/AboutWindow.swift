import AppKit

@MainActor
final class AboutWindow: NSObject {
    private let panel: NSWindow
    private var linkButtons: [NSButton] = []

    override init() {
        panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 300), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        panel.title = localised("About amanu", "О программе amanu")
        panel.isReleasedWhenClosed = false

        let icon = NSImageView()
        icon.image = FeatherIcon.image(size: 72, color: nil)

        let name = NSTextField(labelWithString: "amanu")
        name.font = .systemFont(ofSize: 22, weight: .semibold)

        let version = NSTextField(labelWithString: Self.versionLine ?? "")
        version.font = .systemFont(ofSize: 11)
        version.textColor = .secondaryLabelColor
        version.isHidden = Self.versionLine == nil

        let tagline = NSTextField(labelWithString: localised("Records your meetings and keeps them on this Mac.", "Записывает встречи и держит их на этом Маке."))
        tagline.font = .systemFont(ofSize: 12)
        tagline.textColor = .secondaryLabelColor
        tagline.alignment = .center
        tagline.lineBreakMode = .byWordWrapping
        tagline.maximumNumberOfLines = 0
        tagline.preferredMaxLayoutWidth = 260

        linkButtons = [
            link(localised("Samat Galimov", "Самат Галимов"), Self.authorPage),
            link(localised("Source code on GitHub", "Исходный код на GitHub"), Self.sourceRepository),
            link(localised("Order custom development", "Заказать разработку"), Self.developmentStudio),
        ]
        let links = Self.centeredStack(linkButtons, spacing: 4)
        let stack = Self.centeredStack([icon, name, version, tagline, links], spacing: 10)
        stack.setCustomSpacing(18, after: tagline)
        stack.setCustomSpacing(4, after: name)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -24),
        ])
        panel.contentView = content
        content.layoutSubtreeIfNeeded()
        panel.setContentSize(NSSize(width: Self.width, height: content.fittingSize.height))
        panel.center()
    }

    func show() { panel.makeKeyAndOrderFront(nil) }
    var isVisible: Bool { panel.isVisible }
    var view: NSView? { panel.contentView }
    var title: String { panel.title }
    var offeredLinks: [(title: String, url: String)] { linkButtons.map { ($0.title, $0.identifier?.rawValue ?? "") } }

    private static let width: CGFloat = 340
    static let authorPage = "https://samat.me"
    static let sourceRepository = "https://github.com/gsamat/amanu"
    static var developmentStudio: String { localised("https://fans.dev", "https://fansdev.ru") }

    static var versionLine: String? {
        guard let info = Runtime.appBundle?.infoDictionary, let short = info["CFBundleShortVersionString"] as? String else { return nil }
        let number = (info["CFBundleVersion"] as? String).map { "\(short) (\($0))" } ?? short
        return localised("Version \(number)", "Версия \(number)")
    }

    private static func centeredStack(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = spacing
        return stack
    }

    private func link(_ title: String, _ url: String) -> NSButton {
        SetupLayout.link(title, url, target: self, action: #selector(linkClicked(_:)))
    }

    @objc private func linkClicked(_ sender: NSButton) {
        guard let url = sender.identifier.flatMap({ URL(string: $0.rawValue) }) else { return }
        NSWorkspace.shared.open(url)
    }
}
