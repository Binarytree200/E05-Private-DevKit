import AppKit
import CryptoKit
import IOKit
import UniformTypeIdentifiers

enum DeviceKind {
    case none
    case multiple
    case normal
    case rom
}

struct DeviceState: Equatable {
    let kind: DeviceKind
    let registryID: UInt64?
    var location: Int? = nil

    func matchesROMTransition(from source: DeviceState, record: [String: Any]?) -> Bool {
        guard kind == .rom, registryID != nil, source.kind == .normal,
              let originalID = source.registryID, let port = source.location, port > 0 else { return false }
        return location == port && record?["usb_location"] as? Int == port &&
            (record?["normal_usb_registry_id"] as? NSNumber)?.uint64Value == originalID
    }
}

enum AssistantOperation {
    case application
    case enterROM
    case installRescue

    var executable: String {
        switch self {
        case .application: return "e05-safe-flash"
        case .enterROM: return "e05-enter-rom"
        case .installRescue: return "e05-install-rescue"
        }
    }
}

enum AssistantError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let value): return value
        }
    }
}

private enum InterfaceColor {
    static let accent = NSColor(calibratedRed: 0.02, green: 0.45, blue: 0.41, alpha: 1)
    static let ink = NSColor(calibratedRed: 0.12, green: 0.15, blue: 0.19, alpha: 1)
    static let secondary = NSColor(calibratedRed: 0.43, green: 0.47, blue: 0.52, alpha: 1)
    static let line = NSColor(calibratedRed: 0.88, green: 0.90, blue: 0.92, alpha: 1)
    static let canvas = NSColor(calibratedRed: 0.98, green: 0.985, blue: 0.99, alpha: 1)
}

private final class SidebarItem: NSButton {
    let symbol: String
    private var hovered = false
    private var hoverArea: NSTrackingArea?

    init(_ title: String, symbol: String, target: AnyObject?, action: Selector) {
        self.symbol = symbol
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 9
        setButtonType(.pushOnPushOff)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 42).isActive = true
        setAccessibilityLabel(title)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        hoverArea = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        if let hoverArea { addTrackingArea(hoverArea) }
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        let selected = state == .on
        if selected || hovered || isHighlighted {
            (selected ? NSColor.white : NSColor.black.withAlphaComponent(0.035)).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 9, yRadius: 9).fill()
        }
        let color = selected ? InterfaceColor.accent : InterfaceColor.secondary
        let configuration = NSImage.SymbolConfiguration(pointSize: 15, weight: selected ? .semibold : .regular)
            .applying(.init(paletteColors: [color]))
        if let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(configuration) {
            icon.draw(in: NSRect(x: 14, y: (bounds.height - 18) / 2, width: 18, height: 18))
        }
        let string = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: selected ? .semibold : .medium),
            .foregroundColor: selected ? InterfaceColor.ink : InterfaceColor.secondary,
        ])
        string.draw(at: NSPoint(x: 44, y: (bounds.height - string.size().height) / 2))
    }
}

private final class FirmwareDropView: NSView {
    var onDrop: ((URL) -> Void)?
    var hasSelection = false { didSet { updateBorder() } }
    private var dragInside = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 13
        layer?.borderWidth = 1
        registerForDraggedTypes([.fileURL])
        setAccessibilityLabel("固件镜像，支持拖放文件")
        updateBorder()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func updateBorder() {
        layer?.backgroundColor = (dragInside ? InterfaceColor.accent.withAlphaComponent(0.035) : NSColor.white).cgColor
        layer?.borderColor = (dragInside ? InterfaceColor.accent : InterfaceColor.line).cgColor
        layer?.borderWidth = dragInside ? 2 : 1
    }

    private func urls(_ sender: NSDraggingInfo) -> [URL] {
        sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                              options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard urls(sender).count == 1 else { return [] }
        dragInside = true
        updateBorder()
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { dragInside = false; updateBorder() }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dragInside = false
        updateBorder()
        guard let url = urls(sender).first else { return false }
        onDrop?(url)
        return true
    }
}

private final class FlippedStack: NSStackView {
    override var isFlipped: Bool { true }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let imageSize = 0x10000 * 256
    private let bootBytes = 8192
    private let romVendor = 0x4c4a
    private let romProduct = 0x2942
    private let normalVendor = 0x3654
    private let normalProduct = 0x4b55

    private var window: NSWindow!
    private var statusDot: NSTextField!
    private var statusTitle: NSTextField!
    private var statusDetail: NSTextField!
    private var deviceBadge: NSTextField!
    private var firmwarePathLabel: NSTextField!
    private var firmwareHashLabel: NSTextField!
    private var progress: NSProgressIndicator!
    private var operationLabel: NSTextField!
    private var logView: NSTextView!
    private var chooseButton: NSButton!
    private var flashButton: NSButton!
    private var verifyButton: NSButton!
    private var restoreButton: NSButton!
    private var profileButton: NSButton!
    private var openLogsButton: NSButton!
    private var installRescueButton: NSButton!
    private var timer: Timer?
    private var deviceState = DeviceState(kind: .none, registryID: nil)
    private var selectedImage: URL?
    private var selectedHash: String?
    private var activeProcess: Process?
    private var activeOperation: URL?
    private var activeLaunchID: String?
    private var activeStartedAt: Date?
    private var operationTimer: Timer?
    private var lastDeviceKind: DeviceKind = .none
    private var resourcesValid = false
    private var activity: NSObjectProtocol?
    private var cachedBackup: URL?
    private var activeKind: AssistantOperation = .application
    private var installAfterModeSwitch: DeviceState?
    private var navigation: [SidebarItem] = []
    private var pages: [NSView] = []
    private var pageHost: FlippedStack!
    private var pageTitle: NSTextField!
    private var pageSubtitle: NSTextField!
    private var fileDropView: FirmwareDropView!
    private var stepLabels: [NSTextField] = []
    private var updateHint: NSTextField!
    private var validationSummary: NSTextField!
    private var backupSummary: NSTextField!
    private var historyStack: NSStackView!
    private var logScroll: NSScrollView!
    private var logDisclosure: NSButton!
    private var logHeight: NSLayoutConstraint!
    private var currentSection = 0
    private var logsExpanded = false

    private let fileManager = FileManager.default

    private lazy var appSupport: URL = {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let directory = base.appendingPathComponent("E05 Rescue Assistant", isDirectory: true)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        return directory
    }()

    private var resources: URL {
        Bundle.main.resourceURL!
    }

    private var helperURL: URL {
        resources.appendingPathComponent("e05-safe-flash")
    }

    private var knownGoodImage: URL? {
        let reference = appSupport.appendingPathComponent("known-good", isDirectory: true)
        let image = reference.appendingPathComponent("before.bin")
        guard let expected = AssistantSupport.recordedBackupHash(for: image),
              (try? AssistantSupport.sha256(image)) == expected else { return nil }
        return image
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        buildWindow()
        resourcesValid = validateBundleResources()
        cachedBackup = AssistantSupport.latestVerifiedBackup(in: operationsURL) ?? knownGoodImage
        appendLog("自动核对启动区与固件校验和，无需导入密钥。操作设备时请在 Terminal 中授权。")
        if let previous = historyDirectories.first,
           AssistantSupport.manifest(in: previous)?["complete"] as? Bool != true {
            operationLabel.stringValue = "上次记录：\(AssistantSupport.operationResult(in: previous).title) · 可在备份记录中查看"
        }
        refreshDevice(force: true)
        refreshActions()
        timer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            self?.refreshDevice()
            self?.updateProgressFromLog()
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard activeOperation != nil else { return .terminateNow }
        explainActiveOperation()
        return .terminateCancel
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard activeOperation != nil else { return true }
        explainActiveOperation()
        return false
    }

    private func explainActiveOperation() {
        showAlert(title: "操作仍在进行", message: "请等待本次检查或刷写结束后再关闭窗口，保持 USB 连接。")
    }

    private var operationsURL: URL {
        appSupport.appendingPathComponent("operations", isDirectory: true)
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "关于 E05 救援刷机助手",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "隐藏 E05 救援刷机助手",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        let hideOthers = appMenu.addItem(
            withTitle: "隐藏其他",
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "退出 E05 救援刷机助手",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        NSApp.mainMenu = mainMenu
    }

    private func buildWindow() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 730),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.title = "E05 救援刷机助手"
        window.delegate = self
        window.appearance = NSAppearance(named: .aqua)
        window.minSize = NSSize(width: 900, height: 660)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.center()

        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = InterfaceColor.canvas.cgColor
        window.contentView = root

        let sidebar = NSVisualEffectView()
        sidebar.material = .sidebar
        sidebar.blendingMode = .behindWindow
        sidebar.state = .active
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(sidebar)

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(divider)

        let brand = stack(.horizontal, spacing: 10)
        let brandIcon = symbol("square.stack.3d.up.fill", size: 25, tint: InterfaceColor.accent)
        let brandText = stack(.vertical, spacing: 3)
        brandText.addArrangedSubview(label("E05", size: 18, weight: .semibold))
        brandText.addArrangedSubview(label("救援刷机助手", size: 11, color: InterfaceColor.secondary))
        brand.addArrangedSubview(brandIcon)
        brand.addArrangedSubview(brandText)
        sidebar.addSubview(brand)

        let navigationStack = stack(.vertical, spacing: 5)
        for (index, entry) in [
            ("固件更新", "square.and.arrow.down"),
            ("救援工具", "lifepreserver"),
            ("备份记录", "clock.arrow.circlepath"),
        ].enumerated() {
            let item = SidebarItem(entry.0, symbol: entry.1, target: self, action: #selector(switchSection(_:)))
            item.tag = index
            navigation.append(item)
            navigationStack.addArrangedSubview(item)
            item.widthAnchor.constraint(equalTo: navigationStack.widthAnchor).isActive = true
        }
        sidebar.addSubview(navigationStack)

        let devicePanel = surface()
        sidebar.addSubview(devicePanel)
        let connection = stack(.vertical, spacing: 10)
        connection.addArrangedSubview(label("当前设备", size: 11, weight: .medium, color: InterfaceColor.secondary))
        let connectionTitle = stack(.horizontal, spacing: 7)
        statusDot = label("●", size: 10, color: .tertiaryLabelColor)
        statusTitle = label("等待连接", size: 13, weight: .semibold)
        connectionTitle.addArrangedSubview(statusDot)
        connectionTitle.addArrangedSubview(statusTitle)
        connection.addArrangedSubview(connectionTitle)
        statusDetail = label("用 USB 数据线连接徽章。", size: 11, color: InterfaceColor.secondary)
        statusDetail.maximumNumberOfLines = 4
        statusDetail.lineBreakMode = .byWordWrapping
        connection.addArrangedSubview(statusDetail)
        deviceBadge = label("USB · 未连接", size: 10, weight: .medium, color: InterfaceColor.secondary)
        connection.addArrangedSubview(deviceBadge)
        inset(connection, in: devicePanel, horizontal: 14, vertical: 14)
        statusDetail.widthAnchor.constraint(equalTo: connection.widthAnchor).isActive = true

        validationSummary = label("自动校验 · 无需导入密钥", size: 10, color: InterfaceColor.secondary)
        validationSummary.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(validationSummary)
        profileButton = button("兼容性说明…", action: #selector(showDeviceProfile))
        profileButton.isBordered = false
        profileButton.contentTintColor = InterfaceColor.secondary
        profileButton.image = NSImage(systemSymbolName: "checkmark.shield", accessibilityDescription: nil)
        profileButton.imagePosition = .imageLeading
        profileButton.font = .systemFont(ofSize: 11)
        sidebar.addSubview(profileButton)

        let mainColumn = stack(.vertical, spacing: 22)
        root.addSubview(mainColumn)
        let heading = stack(.horizontal, spacing: 16)
        let headingText = stack(.vertical, spacing: 7)
        pageTitle = label("固件更新", size: 28, weight: .semibold)
        pageSubtitle = label("更新应用固件，保留现有救援层。", size: 12, color: InterfaceColor.secondary)
        headingText.addArrangedSubview(pageTitle)
        headingText.addArrangedSubview(pageSubtitle)
        headingText.setContentHuggingPriority(.defaultLow, for: .horizontal)
        heading.addArrangedSubview(headingText)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        heading.addArrangedSubview(label("v\(version)", size: 11, color: InterfaceColor.secondary))
        mainColumn.addArrangedSubview(heading)

        let body = NSScrollView()
        body.translatesAutoresizingMaskIntoConstraints = false
        body.borderType = .noBorder
        body.drawsBackground = false
        body.hasVerticalScroller = true
        body.autohidesScrollers = true
        body.scrollerStyle = .overlay
        pageHost = FlippedStack()
        pageHost.orientation = .vertical
        pageHost.alignment = .leading
        pageHost.spacing = 0
        pageHost.detachesHiddenViews = true
        pageHost.translatesAutoresizingMaskIntoConstraints = false
        body.documentView = pageHost
        NSLayoutConstraint.activate([
            pageHost.topAnchor.constraint(equalTo: body.contentView.topAnchor),
            pageHost.leadingAnchor.constraint(equalTo: body.contentView.leadingAnchor),
            pageHost.widthAnchor.constraint(equalTo: body.contentView.widthAnchor),
        ])
        body.setContentHuggingPriority(.defaultLow, for: .vertical)
        mainColumn.addArrangedSubview(body)

        pages = [buildUpdatePage(), buildRescuePage(), buildBackupsPage()]
        for page in pages {
            pageHost.addArrangedSubview(page)
            page.widthAnchor.constraint(equalTo: pageHost.widthAnchor).isActive = true
        }

        let footer = stack(.vertical, spacing: 12)
        let footerLine = NSBox()
        footerLine.boxType = .separator
        footer.addArrangedSubview(footerLine)
        let operationRow = stack(.horizontal, spacing: 14)
        operationLabel = label("准备就绪", size: 12, weight: .medium)
        operationLabel.maximumNumberOfLines = 2
        operationLabel.lineBreakMode = .byWordWrapping
        operationLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        operationRow.addArrangedSubview(operationLabel)
        flashButton = button("开始更新", action: #selector(flashFirmware), prominent: true)
        flashButton.widthAnchor.constraint(equalToConstant: 132).isActive = true
        flashButton.heightAnchor.constraint(equalToConstant: 34).isActive = true
        operationRow.addArrangedSubview(flashButton)
        footer.addArrangedSubview(operationRow)
        progress = NSProgressIndicator()
        progress.style = .bar
        progress.controlSize = .small
        progress.isIndeterminate = false
        progress.minValue = 0
        progress.maxValue = 100
        progress.doubleValue = 0
        progress.isHidden = true
        footer.addArrangedSubview(progress)
        let detailsRow = stack(.horizontal, spacing: 12)
        logDisclosure = button("显示日志", action: #selector(toggleLogs))
        logDisclosure.isBordered = false
        logDisclosure.font = .systemFont(ofSize: 11)
        logDisclosure.contentTintColor = InterfaceColor.secondary
        logDisclosure.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)
        logDisclosure.imagePosition = .imageTrailing
        detailsRow.addArrangedSubview(logDisclosure)
        let filler = NSView()
        filler.setContentHuggingPriority(.defaultLow, for: .horizontal)
        detailsRow.addArrangedSubview(filler)
        detailsRow.addArrangedSubview(label("操作记录保存在这台 Mac", size: 10, color: InterfaceColor.secondary))
        footer.addArrangedSubview(detailsRow)
        logScroll = NSScrollView()
        logScroll.hasVerticalScroller = true
        logScroll.autohidesScrollers = true
        logScroll.borderType = .noBorder
        logScroll.wantsLayer = true
        logScroll.layer?.cornerRadius = 9
        logView = NSTextView()
        logView.isEditable = false
        logView.isSelectable = true
        logView.backgroundColor = NSColor(calibratedWhite: 0.95, alpha: 1)
        logView.textColor = InterfaceColor.secondary
        logView.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        logView.textContainerInset = NSSize(width: 12, height: 10)
        logView.string = "日志会显示在这里。\n"
        logScroll.documentView = logView
        logHeight = logScroll.heightAnchor.constraint(equalToConstant: 138)
        logHeight.isActive = true
        footer.addArrangedSubview(logScroll)
        logScroll.isHidden = true
        mainColumn.addArrangedSubview(footer)
        for view in [heading, body, footer] {
            view.widthAnchor.constraint(equalTo: mainColumn.widthAnchor).isActive = true
        }
        let footerViews: [NSView] = [footerLine, operationRow, progress, detailsRow, logScroll]
        for view in footerViews {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalTo: footer.widthAnchor).isActive = true
        }

        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 216),
            divider.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            divider.topAnchor.constraint(equalTo: root.topAnchor),
            divider.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
            brand.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 24),
            brand.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 65),
            navigationStack.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 12),
            navigationStack.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -12),
            navigationStack.topAnchor.constraint(equalTo: brand.bottomAnchor, constant: 31),
            devicePanel.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 14),
            devicePanel.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -14),
            devicePanel.bottomAnchor.constraint(equalTo: validationSummary.topAnchor, constant: -22),
            validationSummary.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 24),
            validationSummary.bottomAnchor.constraint(equalTo: profileButton.topAnchor, constant: -4),
            profileButton.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 21),
            profileButton.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -23),
            mainColumn.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: 34),
            mainColumn.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -34),
            mainColumn.topAnchor.constraint(equalTo: root.topAnchor, constant: 63),
            mainColumn.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -24),
        ])
        selectSection(0)
        window.makeKeyAndOrderFront(nil)
    }

    private func buildUpdatePage() -> NSView {
        let page = stack(.vertical, spacing: 23)
        let steps = stack(.horizontal, spacing: 0)
        steps.distribution = .fillEqually
        for title in ["1  选择固件", "2  进入救援模式", "3  写入并校验"] {
            let item = label(title, size: 11, weight: .medium, color: InterfaceColor.secondary)
            steps.addArrangedSubview(item)
            stepLabels.append(item)
        }
        page.addArrangedSubview(steps)

        let fileSection = stack(.vertical, spacing: 10)
        fileSection.addArrangedSubview(label("固件镜像", size: 12, weight: .semibold))
        fileDropView = FirmwareDropView()
        fileDropView.translatesAutoresizingMaskIntoConstraints = false
        fileDropView.heightAnchor.constraint(equalToConstant: 118).isActive = true
        fileDropView.onDrop = { [weak self] url in
            guard let self, self.resourcesValid, self.activeOperation == nil else { return }
            do { try self.selectCandidate(url) }
            catch { self.showAlert(title: "固件不可用", message: error.localizedDescription) }
        }
        let fileRow = stack(.horizontal, spacing: 15)
        fileRow.addArrangedSubview(symbol("doc.zipper", size: 31, tint: InterfaceColor.accent))
        let fileText = stack(.vertical, spacing: 7)
        firmwarePathLabel = label("选择固件，或将文件拖到这里", size: 14, weight: .medium)
        firmwarePathLabel.lineBreakMode = .byTruncatingMiddle
        firmwareHashLabel = label("支持完整的 16 MiB 固件镜像", size: 11, color: InterfaceColor.secondary)
        firmwareHashLabel.lineBreakMode = .byTruncatingMiddle
        fileText.addArrangedSubview(firmwarePathLabel)
        fileText.addArrangedSubview(firmwareHashLabel)
        fileText.setContentHuggingPriority(.defaultLow, for: .horizontal)
        fileText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        firmwarePathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        firmwareHashLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        fileRow.addArrangedSubview(fileText)
        chooseButton = button("选择文件…", action: #selector(chooseFirmware))
        fileRow.addArrangedSubview(chooseButton)
        inset(fileRow, in: fileDropView, horizontal: 20, vertical: 20)
        fileSection.addArrangedSubview(fileDropView)
        fileDropView.widthAnchor.constraint(equalTo: fileSection.widthAnchor).isActive = true
        page.addArrangedSubview(fileSection)

        let hint = stack(.horizontal, spacing: 9)
        hint.addArrangedSubview(symbol("info.circle", size: 13, tint: InterfaceColor.secondary))
        updateHint = label("连接设备并进入救援模式后，即可开始更新。", size: 12, color: InterfaceColor.secondary)
        updateHint.maximumNumberOfLines = 2
        updateHint.lineBreakMode = .byWordWrapping
        hint.addArrangedSubview(updateHint)
        page.addArrangedSubview(hint)

        let protection = surface()
        let protectionRow = stack(.horizontal, spacing: 12)
        protectionRow.addArrangedSubview(symbol("checkmark.shield", size: 23, tint: InterfaceColor.accent))
        let protectionText = stack(.vertical, spacing: 5)
        protectionText.addArrangedSubview(label("保留救援层，更新前自动备份", size: 12, weight: .medium))
        let detail = label("应用更新保留前 8 KiB，写入后完整读回校验。", size: 11, color: InterfaceColor.secondary)
        detail.maximumNumberOfLines = 2
        protectionText.addArrangedSubview(detail)
        protectionRow.addArrangedSubview(protectionText)
        inset(protectionRow, in: protection, horizontal: 17, vertical: 17)
        page.addArrangedSubview(protection)
        for view in [steps, fileSection, hint, protection] {
            view.widthAnchor.constraint(equalTo: page.widthAnchor).isActive = true
        }
        return page
    }

    private func buildRescuePage() -> NSView {
        let page = stack(.vertical, spacing: 19)
        let help = stack(.horizontal, spacing: 12)
        help.addArrangedSubview(symbol("cable.connector", size: 24, tint: InterfaceColor.accent))
        let helpText = stack(.vertical, spacing: 5)
        helpText.addArrangedSubview(label("主程序无法启动？", size: 13, weight: .semibold))
        let detail = label("已安装 R2 时，保持 USB 连接，长按下方按钮约 12 秒后松开。", size: 12, color: InterfaceColor.secondary)
        detail.maximumNumberOfLines = 2
        detail.lineBreakMode = .byWordWrapping
        helpText.addArrangedSubview(detail)
        help.addArrangedSubview(helpText)
        page.addArrangedSubview(help)

        let tools = surface()
        let rows = stack(.vertical, spacing: 0)
        installRescueButton = button("安装 R2…", action: #selector(installRescue))
        verifyButton = button("检查 R2", action: #selector(verifyRescue))
        restoreButton = button("恢复最近备份", action: #selector(restoreLatest))
        let entries: [(String, String, String, NSButton)] = [
            ("shield.lefthalf.filled", "首次安装救援层", "正常模式或 ROM 均可开始，先备份再安装。", installRescueButton),
            ("checkmark.shield", "检查救援层", "核对当前 R2 启动区和设备资料。", verifyButton),
            ("arrow.uturn.backward", "恢复应用", "使用有效恢复镜像，保留现有救援层。", restoreButton),
        ]
        for (index, entry) in entries.enumerated() {
            let row = actionRow(symbol: entry.0, title: entry.1, detail: entry.2, button: entry.3)
            rows.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
            if index < entries.count - 1 {
                let line = NSBox()
                line.boxType = .separator
                rows.addArrangedSubview(line)
                line.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
            }
        }
        inset(rows, in: tools, horizontal: 18, vertical: 3)
        page.addArrangedSubview(tools)
        let note = label("首次安装会更新启动区；后续应用更新保留救援层。", size: 11, color: InterfaceColor.secondary)
        note.maximumNumberOfLines = 2
        page.addArrangedSubview(note)
        for view in [help, tools, note] {
            view.widthAnchor.constraint(equalTo: page.widthAnchor).isActive = true
        }
        return page
    }

    private func buildBackupsPage() -> NSView {
        let page = stack(.vertical, spacing: 22)
        let backupPanel = surface()
        let row = stack(.horizontal, spacing: 14)
        row.addArrangedSubview(symbol("externaldrive.badge.timemachine", size: 28, tint: InterfaceColor.accent))
        let information = stack(.vertical, spacing: 6)
        information.addArrangedSubview(label("本机备份", size: 14, weight: .semibold))
        backupSummary = label("每次刷写前保存并核对完整镜像。", size: 12, color: InterfaceColor.secondary)
        backupSummary.maximumNumberOfLines = 2
        information.addArrangedSubview(backupSummary)
        information.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(information)
        openLogsButton = button("打开文件夹", action: #selector(openLogs))
        row.addArrangedSubview(openLogsButton)
        inset(row, in: backupPanel, horizontal: 20, vertical: 21)
        page.addArrangedSubview(backupPanel)
        page.addArrangedSubview(label("最近操作", size: 12, weight: .semibold))
        historyStack = stack(.vertical, spacing: 14)
        page.addArrangedSubview(historyStack)
        let restoreLink = button("前往恢复应用  →", action: #selector(showRescuePage))
        restoreLink.isBordered = false
        restoreLink.contentTintColor = InterfaceColor.accent
        page.addArrangedSubview(restoreLink)
        backupPanel.widthAnchor.constraint(equalTo: page.widthAnchor).isActive = true
        historyStack.widthAnchor.constraint(equalTo: page.widthAnchor).isActive = true
        return page
    }

    private func stack(_ orientation: NSUserInterfaceLayoutOrientation, spacing: CGFloat) -> NSStackView {
        let view = NSStackView()
        view.orientation = orientation
        view.alignment = orientation == .vertical ? .leading : .centerY
        view.distribution = .fill
        view.spacing = spacing
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }

    private func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
                       color: NSColor = InterfaceColor.ink) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        return field
    }

    private func surface() -> NSView {
        let view = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.white.cgColor
        view.layer?.borderColor = InterfaceColor.line.cgColor
        view.layer?.borderWidth = 1
        view.layer?.cornerRadius = 12
        return view
    }

    private func symbol(_ name: String, size: CGFloat, tint: NSColor) -> NSImageView {
        let view = NSImageView()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: .regular))
        view.contentTintColor = tint
        view.imageScaling = .scaleProportionallyUpOrDown
        view.setAccessibilityElement(false)
        view.widthAnchor.constraint(equalToConstant: size + 4).isActive = true
        view.heightAnchor.constraint(equalToConstant: size + 4).isActive = true
        return view
    }

    private func inset(_ content: NSView, in parent: NSView, horizontal: CGFloat, vertical: CGFloat) {
        content.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: horizontal),
            content.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -horizontal),
            content.topAnchor.constraint(equalTo: parent.topAnchor, constant: vertical),
            content.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -vertical),
        ])
    }

    private func actionRow(symbol name: String, title: String, detail: String, button: NSButton) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        let row = stack(.horizontal, spacing: 13)
        row.addArrangedSubview(symbol(name, size: 22, tint: InterfaceColor.accent))
        let text = stack(.vertical, spacing: 6)
        text.addArrangedSubview(label(title, size: 13, weight: .medium))
        let description = label(detail, size: 11, color: InterfaceColor.secondary)
        description.maximumNumberOfLines = 2
        description.lineBreakMode = .byWordWrapping
        description.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        text.addArrangedSubview(description)
        text.setContentHuggingPriority(.defaultLow, for: .horizontal)
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(text)
        row.addArrangedSubview(button)
        inset(row, in: container, horizontal: 0, vertical: 21)
        return container
    }

    private func button(_ title: String, action: Selector, prominent: Bool = false) -> NSButton {
        let value = NSButton(title: title, target: self, action: action)
        value.translatesAutoresizingMaskIntoConstraints = false
        value.bezelStyle = .rounded
        value.controlSize = .regular
        value.font = .systemFont(ofSize: 12, weight: .medium)
        value.setContentHuggingPriority(.required, for: .horizontal)
        value.setContentCompressionResistancePriority(.required, for: .horizontal)
        if prominent {
            value.bezelColor = InterfaceColor.accent
            value.contentTintColor = .white
        }
        return value
    }

    @objc private func switchSection(_ sender: NSButton) { selectSection(sender.tag) }

    @objc private func showRescuePage() { selectSection(1) }

    private func selectSection(_ index: Int) {
        currentSection = index
        let titles = ["固件更新", "救援工具", "备份记录"]
        let subtitles = [
            "更新应用固件，保留现有救援层。",
            "安装救援入口，检查启动层，或恢复原应用。",
            "查看本机备份和每一次操作的校验记录。",
        ]
        pageTitle.stringValue = titles[index]
        pageSubtitle.stringValue = subtitles[index]
        for (position, view) in pages.enumerated() { view.isHidden = position != index }
        for (position, button) in navigation.enumerated() {
            button.state = position == index ? .on : .off
            button.layer?.backgroundColor = (position == index ? NSColor.white : NSColor.clear).cgColor
            button.needsDisplay = true
        }
        flashButton.isHidden = index != 0
        if index == 2 { refreshHistory() }
        window.contentView?.layoutSubtreeIfNeeded()
    }

    @objc private func toggleLogs() {
        logsExpanded.toggle()
        logScroll.isHidden = !logsExpanded
        logDisclosure.title = logsExpanded ? "收起日志" : "显示日志"
        logDisclosure.image = NSImage(systemSymbolName: logsExpanded ? "chevron.up" : "chevron.down",
                                       accessibilityDescription: nil)
        window.contentView?.layoutSubtreeIfNeeded()
    }

    @objc private func showDeviceProfile() {
        let alert = NSAlert()
        alert.messageText = "E05 兼容性说明"
        alert.informativeText = """
        助手会核对设备响应、Flash 型号和前 8 KiB 启动区。首次安装只接受已验证的原厂版或相同的 R2。显示 ROM 已连接仅代表连接成功。

        应用更新要求已安装 R2，并检查候选固件的两级 CRC。助手保留徽章当前的启动区和应用之外的数据。

        换 Mac 无需导入密钥文件。Terminal 要求的是当前 Mac 的管理员密码。
        """
        alert.addButton(withTitle: "完成")
        alert.runModal()
    }

    private var historyDirectories: [URL] {
        ((try? fileManager.contentsOfDirectory(at: operationsURL,
            includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .filter { fileManager.fileExists(atPath: $0.appendingPathComponent("request.json").path) }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    @objc private func showHistoryDetail(_ sender: NSButton) {
        guard let name = sender.identifier?.rawValue else { return }
        let directory = operationsURL.appendingPathComponent(name, isDirectory: true)
        let result = AssistantSupport.operationResult(in: directory)
        let alert = NSAlert()
        alert.messageText = result.title
        alert.informativeText = "\(result.guidance)\n\n本次记录：\(name)"
        alert.addButton(withTitle: "关闭")
        alert.addButton(withTitle: "打开本次记录")
        if alert.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.open(directory) }
    }

    private func refreshHistory() {
        guard let historyStack else { return }
        for view in historyStack.arrangedSubviews {
            historyStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        let directories = historyDirectories.prefix(5)
        var displayed = 0
        for directory in directories {
            guard let data = try? Data(contentsOf: directory.appendingPathComponent("request.json")),
                  let request = try? JSONSerialization.jsonObject(with: data) as? [String: String],
                  let title = request["label"] else { continue }
            let manifest = AssistantSupport.manifest(in: directory)
            let complete = manifest?["complete"] as? Bool == true
            let row = stack(.horizontal, spacing: 10)
            row.addArrangedSubview(symbol(complete ? "checkmark.circle" : "clock", size: 15,
                                         tint: complete ? InterfaceColor.accent : InterfaceColor.secondary))
            let titleLabel = label(title, size: 12)
            titleLabel.lineBreakMode = .byTruncatingMiddle
            titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
            row.addArrangedSubview(titleLabel)
            let running = activeOperation?.lastPathComponent == directory.lastPathComponent
            let result = AssistantSupport.operationResult(in: directory)
            let detail = button(running ? "进行中" : result.title + " ›", action: #selector(showHistoryDetail(_:)))
            detail.identifier = NSUserInterfaceItemIdentifier(directory.lastPathComponent)
            detail.isBordered = false
            detail.isEnabled = !running
            detail.toolTip = result.guidance
            row.addArrangedSubview(detail)
            row.toolTip = directory.path
            historyStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: historyStack.widthAnchor).isActive = true
            displayed += 1
        }
        if displayed == 0 {
            let empty = stack(.vertical, spacing: 7)
            empty.addArrangedSubview(label("还没有刷写记录", size: 13, weight: .medium))
            empty.addArrangedSubview(label("完成一次操作后，会在这里显示结果和备份。", size: 11, color: InterfaceColor.secondary))
            historyStack.addArrangedSubview(empty)
        }
    }

    private func validateBundleResources() -> Bool {
        let required = [
            "e05-safe-flash",
            "e05-install-rescue",
            "e05-enter-rom",
            "E05-operate",
            "factory-boot-8k.bin",
            "r2-boot-8k.bin",
        ]
        guard let manifestURL = optionalResource("resource-manifest.json"),
              let data = try? Data(contentsOf: manifestURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            showAlert(title: "安装包不完整", message: "缺少资源完整性清单，已停止所有刷写操作。")
            return false
        }
        guard Set(required) == Set(object.keys) else {
            showAlert(title: "安装包不完整", message: "安全刷写程序或救援证据缺失，已停止所有刷写操作。")
            return false
        }
        for (name, expected) in object {
            guard let url = optionalResource(name),
                  let actual = try? sha256(url),
                  actual == expected else {
                showAlert(title: "资源校验失败", message: "\(name) 与发布清单不一致，已停止所有刷写操作。")
                return false
            }
        }
        guard ["e05-safe-flash", "e05-install-rescue", "e05-enter-rom", "E05-operate"].allSatisfy({
            fileManager.isExecutableFile(atPath: resources.appendingPathComponent($0).path)
        }) else {
            showAlert(title: "刷写程序不可执行", message: "安全刷写程序权限异常，已停止所有刷写操作。")
            return false
        }
        return true
    }

    private func optionalResource(_ name: String) -> URL? {
        let url = resources.appendingPathComponent(name)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    private func refreshDevice(force: Bool = false) {
        guard activeOperation == nil else { return }
        let state = detectDevice()
        deviceState = state
        if force || state.kind != lastDeviceKind {
            lastDeviceKind = state.kind
            switch state.kind {
            case .normal:
                statusDot.textColor = InterfaceColor.accent
                statusTitle.stringValue = "E05 已连接"
                statusDetail.stringValue = "可安装救援层，或进入救援模式更新。"
                deviceBadge.stringValue = "USB · 正常模式"
                deviceBadge.textColor = InterfaceColor.secondary
                appendLog("设备已连接：正常应用 3654:4b55")
            case .rom:
                statusDot.textColor = InterfaceColor.accent
                statusTitle.stringValue = "救援模式"
                statusDetail.stringValue = "首次使用请到「救援工具」安装 R2。"
                deviceBadge.stringValue = "USB · ROM 已连接"
                deviceBadge.textColor = InterfaceColor.accent
                appendLog("设备已连接：ROM 救援模式 4c4a:2942")
            case .none:
                statusDot.textColor = InterfaceColor.secondary
                statusTitle.stringValue = "未连接设备"
                statusDetail.stringValue = "连接 USB 数据线，并保持徽章亮屏。"
                deviceBadge.stringValue = "USB · 等待连接"
                deviceBadge.textColor = InterfaceColor.secondary
            case .multiple:
                statusDot.textColor = .systemOrange
                statusTitle.stringValue = "检测到多个设备"
                statusDetail.stringValue = "请只连接本次要操作的徽章。"
                deviceBadge.stringValue = "USB · 等待选择"
                deviceBadge.textColor = InterfaceColor.secondary
            }
            refreshActions()
        }
    }

    private func detectDevice() -> DeviceState {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator) == KERN_SUCCESS else {
            return DeviceState(kind: .none, registryID: nil)
        }
        defer { IOObjectRelease(iterator) }
        var match = DeviceState(kind: .none, registryID: nil)
        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            defer { IOObjectRelease(service) }
            guard let vendor = integerProperty(service, "idVendor"),
                  let product = integerProperty(service, "idProduct") else { continue }
            let kind: DeviceKind
            if vendor == romVendor && product == romProduct { kind = .rom }
            else if vendor == normalVendor && product == normalProduct { kind = .normal }
            else { continue }
            if match.kind != .none { return DeviceState(kind: .multiple, registryID: nil) }
            var id: UInt64 = 0
            let identified = IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS && id != 0
            match = DeviceState(kind: kind, registryID: identified ? id : nil, location: integerProperty(service, "locationID"))
        }
        return match
    }

    private func integerProperty(_ service: io_service_t, _ name: String) -> Int? {
        guard let value = IORegistryEntryCreateCFProperty(service, name as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        return (value as? NSNumber)?.intValue
    }

    private func refreshActions() {
        let romReady = deviceState.kind == .rom
        let idle = activeOperation == nil
        installRescueButton.isEnabled = resourcesValid && idle && deviceState.registryID != nil
        chooseButton.isEnabled = resourcesValid && idle
        flashButton.isEnabled = resourcesValid && idle && romReady && selectedImage != nil && selectedHash != nil
        verifyButton.isEnabled = resourcesValid && idle && romReady
        restoreButton.isEnabled = resourcesValid && idle && romReady && cachedBackup != nil
        restoreButton.title = cachedBackup?.deletingLastPathComponent().lastPathComponent == "known-good" ? "恢复原应用" : "恢复最近备份"
        profileButton.isEnabled = resourcesValid && idle
        validationSummary.stringValue = resourcesValid ? "自动校验 · 无需导入密钥" : "安装包校验失败"
        backupSummary.stringValue = cachedBackup == nil ? "首次刷写后，这里会保存完整备份。" :
            (cachedBackup?.deletingLastPathComponent().lastPathComponent == "known-good" ? "原应用恢复镜像已准备好。" : "已有通过完整性检查的恢复镜像。")
        progress.isHidden = idle && progress.doubleValue == 0
        stepLabels[0].stringValue = selectedImage == nil ? "1  选择固件" : "✓  固件已选择"
        stepLabels[0].textColor = selectedImage == nil ? InterfaceColor.secondary : InterfaceColor.accent
        stepLabels[1].stringValue = romReady ? "✓  救援模式" : "2  进入救援模式"
        stepLabels[1].textColor = romReady || selectedImage != nil ? InterfaceColor.accent : InterfaceColor.secondary
        stepLabels[2].textColor = !idle && activeKind == .application ? InterfaceColor.accent : InterfaceColor.secondary
        if !idle {
            updateHint.stringValue = "操作进行中，请保持 USB 连接。"
        } else {
            switch deviceState.kind {
            case .none: updateHint.stringValue = "连接徽章并进入救援模式后，即可开始更新。"
            case .multiple: updateHint.stringValue = "请断开其他徽章，只保留本次要更新的设备。"
            case .normal: updateHint.stringValue = "已装 R2 时，长按下方按钮约 12 秒进入救援模式。"
            case .rom: updateHint.stringValue = selectedImage == nil ? "救援模式已就绪，请选择要刷入的镜像。" : "设备已准备好，可以开始更新。"
            }
        }
        flashButton.title = !idle && activeKind == .application ? "正在更新…" : "开始更新"
        if currentSection == 2 { refreshHistory() }
    }

    @objc private func chooseFirmware() {
        pickImage(title: "选择 E05 16 MiB 固件", using: selectCandidate)
    }

    @objc private func installRescue() {
        guard activeOperation == nil else { return }
        let current = detectDevice()
        guard current.registryID != nil else {
            showAlert(title: "尚未连接 E05", message: "请将开机的徽章用 USB 数据线直连 Mac。原厂界面亮着时反复短按下键保持亮屏，切换黑屏后停手。")
            return
        }
        let alert = NSAlert()
        alert.messageText = "首次安装 R2 手动救援层？"
        alert.informativeText = """
        \(current.kind == .rom ? "已连接 ROM，无需按键，将直接开始备份。" : "原厂界面亮着时，反复短按下键保持亮屏，不要长按。第一次输入管理员密码时也要继续短按。切换时一黑屏就停手，等待助手确认 ROM。")
        助手会读取整片 16 MiB 两次，核对一致后才允许安装。请在 Terminal 提示时输入本机管理员密码。
        安装只写入前 8 KiB，保留原应用、配置内容和用户数据，写后完整读回校验。
        已经装有相同 R2 时，只检查并跳过写入。

        首次安装需要擦写启动区，期间断电仍可能需要硬件下载器修复。安装完成后的应用刷写才会禁止改动 R2。
        只接受已验证的原厂启动版本或相同 R2。其他批次的 E05 兼容性尚未确认。

        全程保持 USB 连接。进入 ROM 后，直到备份、写入和校验结束都不要按键或拔线。
        """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "备份并安装 R2")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if current.kind == .normal {
            guard let port = current.location, port > 0 else {
                showAlert(title: "无法确认 USB 端口", message: "请重新连接一台徽章，再开始安装。")
                return
            }
            installAfterModeSwitch = current
            launchHelper(arguments: ["--enter-rom-once"], label: "首刷：正常固件切换 ROM", target: current, kind: .enterROM)
        } else {
            launchHelper(arguments: ["--install-r2-once", "E05-INSTALL-R2-BOOT-8K"],
                         label: "首次安装 R2 救援层", target: current, kind: .installRescue)
        }
    }

    private func pickImage(title: String, using completion: @escaping (URL) throws -> Void) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = "选择"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.data]
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            do {
                try completion(url)
            } catch {
                self.showAlert(title: "固件不可用", message: error.localizedDescription)
            }
        }
    }

    private func selectCandidate(_ url: URL) throws {
        selectedImage = nil
        selectedHash = nil
        firmwarePathLabel.stringValue = "选择固件，或将文件拖到这里"
        firmwarePathLabel.toolTip = nil
        firmwareHashLabel.stringValue = "支持完整的 16 MiB 固件镜像"
        firmwareHashLabel.toolTip = nil
        fileDropView.hasSelection = false
        chooseButton.title = "选择文件…"
        refreshActions()
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        guard values.fileSize == imageSize else {
            throw AssistantError.message("镜像必须恰好为 16 MiB；当前文件大小为 \(values.fileSize ?? 0) 字节。")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let prefix = try handle.read(upToCount: bootBytes) ?? Data()
        guard prefix.count == bootBytes,
              let reference = optionalResource("r2-boot-8k.bin"),
              try Data(contentsOf: reference) == prefix else {
            throw AssistantError.message("镜像的前 8 KiB 不是已验证的 R2 救援启动层。为避免覆盖救援入口，已拒绝该固件。")
        }
        let hash = try sha256(url)
        try validateCandidate(url, hash: hash)
        selectedImage = url
        selectedHash = hash
        firmwarePathLabel.stringValue = url.deletingLastPathComponent().lastPathComponent == "known-good" ? "原应用恢复镜像.bin" : url.lastPathComponent
        firmwarePathLabel.toolTip = url.path
        firmwareHashLabel.stringValue = "16 MiB  ·  CRC 校验通过  ·  SHA-256 \(hash.prefix(10))…"
        firmwareHashLabel.toolTip = "SHA-256: \(hash)\n\(url.path)"
        fileDropView.hasSelection = true
        chooseButton.title = "更换文件…"
        appendLog("已选择固件：\(url.lastPathComponent)")
        appendLog("镜像 SHA-256：\(hash)")
        refreshActions()
    }

    @objc private func flashFirmware() {
        guard let selectedImage, let selectedHash else { return }
        let target = deviceState
        guard target.kind == .rom else {
            showAlert(title: "尚未进入救援模式", message: "请连接设备并按住下方按钮约 12 秒，确认状态变为“ROM 救援模式”。")
            return
        }
        let alert = NSAlert()
        alert.messageText = "开始安全刷写？"
        alert.informativeText = """
        镜像：\(selectedImage.lastPathComponent)
        SHA-256：\(selectedHash)

        将写入：应用区
        强制保留：R2 前 8 KiB、OTP、配置、设备密钥区和用户数据
        写入前备份：两次完整 16 MiB 读取
        写入后校验：完整 16 MiB 字节比较

        操作中不要拔线或按键。
        """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "开始刷写")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        launchHelper(
            arguments: ["--flash-image", selectedImage.path, selectedHash, "E05-R2-APP-ONLY"],
            label: "刷写 \(selectedImage.lastPathComponent)", target: target
        )
    }

    @objc private func verifyRescue() {
        guard deviceState.kind == .rom else {
            showAlert(title: "请先进入救援模式", message: "按住下方按钮约 12 秒后松开，等待电脑识别 ROM。")
            return
        }
        launchHelper(arguments: ["--verify-rescue"], label: "检查 R2 救援层", target: deviceState)
    }

    @objc private func restoreLatest() {
        guard var backup = cachedBackup else {
            showAlert(title: "没有可用备份", message: "尚未找到由助手保存的完整设备备份。")
            return
        }
        let target = deviceState
        guard target.kind == .rom else {
            showAlert(title: "请先进入救援模式", message: "恢复前需要保持 ROM 救援模式连接。")
            return
        }
        if let original = knownGoodImage, original != backup {
            let source = NSAlert()
            source.messageText = "选择恢复来源"
            source.informativeText = "原应用曾在这台徽章上正常启动。最近备份保存了刷写前的内容，其中也可能包含导致重启的固件。"
            source.addButton(withTitle: "使用已验证原应用")
            source.addButton(withTitle: "使用最近备份")
            source.addButton(withTitle: "取消")
            switch source.runModal() {
            case .alertFirstButtonReturn: backup = original
            case .alertSecondButtonReturn: break
            default: return
            }
        }
        guard let hash = AssistantSupport.recordedBackupHash(for: backup) else {
            showAlert(title: "备份缺少校验记录", message: "请打开备份记录，核对这份镜像的来源。")
            return
        }
        do {
            try validateCandidate(backup, hash: hash)
        } catch {
            showAlert(title: "备份不可用", message: error.localizedDescription)
            return
        }
        let alert = NSAlert()
        let knownGood = backup.deletingLastPathComponent().lastPathComponent == "known-good"
        alert.messageText = knownGood ? "恢复已验证的原应用？" : "恢复到最近备份？"
        alert.informativeText = knownGood
            ? "使用此前读出并验证的正常原应用。刷写前仍会新建备份，并保留设备当前 R2、配置和应用区外数据。"
            : "应用区会恢复为上一次刷写前的内容。R2 救援层、配置和当前用户数据仍会保留。"
        alert.informativeText += "\n\n镜像：\(backup.deletingLastPathComponent().lastPathComponent)/\(backup.lastPathComponent)\nSHA-256：\(hash)"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "恢复")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        launchHelper(
            arguments: ["--flash-image", backup.path, hash, "E05-R2-APP-ONLY"],
            label: knownGood ? "恢复已验证原应用" : "恢复最近备份", target: target
        )
    }

    @objc private func openLogs() {
        try? fileManager.createDirectory(at: operationsURL, withIntermediateDirectories: true)
        NSWorkspace.shared.open(operationsURL)
    }

    private func validateCandidate(_ image: URL, hash: String) throws {
        let process = Process()
        process.executableURL = helperURL
        process.arguments = ["--validate-image", image.path, hash, "E05-R2-APP-ONLY"]
        let staging = appSupport.appendingPathComponent("preflight-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        defer { try? fileManager.removeItem(at: staging) }
        for name in ["r2-boot-8k.bin"] {
            try fileManager.copyItem(at: resources.appendingPathComponent(name), to: staging.appendingPathComponent(name))
        }
        var environment = ProcessInfo.processInfo.environment
        environment["E05_RESOURCE_DIR"] = staging.path
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let detail = String(data: data, encoding: .utf8) ?? ""
            throw AssistantError.message("应用区结构、校验和或设备资料不匹配，已在请求管理员权限前停止。\n\(detail)")
        }
    }

    private func launchHelper(arguments: [String], label: String, target: DeviceState, kind: AssistantOperation = .application) {
        guard activeOperation == nil else { return }
        guard resourcesValid else {
            showAlert(title: "安装包校验未通过", message: "请重新取得完整的 E05 救援刷机助手，当前安装包不会执行任何刷写。")
            return
        }
        do {
            let current = detectDevice()
            let expectedKind: DeviceKind = kind == .enterROM ? .normal : .rom
            guard current == target, current.kind == expectedKind, let registryID = current.registryID else {
                throw AssistantError.message("设备连接已变化。请重新确认设备连接状态后再操作。")
            }
            if arguments.first == "--flash-image" {
                try validateCandidate(URL(fileURLWithPath: arguments[1]), hash: arguments[2])
            }
            let operation = try createOperation(label: label)
            let log = operation.appendingPathComponent("live.log")
            let operationResources = operation.appendingPathComponent("resources", isDirectory: true)
            try fileManager.createDirectory(at: operationResources, withIntermediateDirectories: true)
            // The command runs in a private operation directory. Copy the
            // dispatcher and all of its concrete helpers so the shell cannot
            // accidentally reach a different installed app version or a
            // resource outside this operation.
            for name in ["E05-operate", "e05-safe-flash", "e05-install-rescue", "e05-enter-rom"] {
                guard let source = optionalResource(name) else {
                    throw AssistantError.message("安装包缺少 \(name)")
                }
                let destination = operationResources.appendingPathComponent(name)
                try fileManager.copyItem(at: source, to: destination)
                try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)
            }
            for name in ["r2-boot-8k.bin", "factory-boot-8k.bin"] {
                guard let source = optionalResource(name) else {
                    throw AssistantError.message("安装包缺少 \(name)")
                }
                try fileManager.copyItem(at: source, to: operationResources.appendingPathComponent(name))
            }
            let launchID = UUID().uuidString
            let operationScript = operation.appendingPathComponent(AssistantSupport.operationCommandName)
            let script = AssistantSupport.operationShellScript(
                operationDirectory: operation,
                resourceDirectory: operationResources,
                registryID: registryID,
                arguments: arguments,
                launchID: launchID
            )
            try script.write(to: operationScript, atomically: true, encoding: .utf8)
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: operationScript.path)
            try Data().write(to: log)
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: log.path)
            // `open` returns after handing the .command to Terminal; that is
            // not proof that the shell started. The operation itself writes
            // this marker. Its absence is reported as an indeterminate launch.
            try ("E05_OPERATION_LAUNCH_REQUESTED\n").write(
                to: operation.appendingPathComponent("launch.log"),
                atomically: true,
                encoding: .utf8
            )

            // `open -a Terminal <path.command>` keeps the command attached to
            // a real Terminal TTY for the one interactive `sudo` prompt. It
            // avoids AppleScript Terminal automation and its dictionary/permission
            // failure modes; the command is launched directly by LaunchServices.
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = ["-a", "Terminal", operationScript.path]
            let errorPipe = Pipe()
            process.standardError = errorPipe
            process.terminationHandler = { [weak self] process in
                let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
                let errorText = String(data: errorData, encoding: .utf8) ?? ""
                DispatchQueue.main.async {
                    guard let self, self.activeLaunchID == launchID else { return }
                    self.activeProcess = nil
                    if process.terminationStatus != 0 {
                        self.finishTerminalOperation(
                            launchID: launchID,
                            fallbackStatus: process.terminationStatus,
                            message: errorText.isEmpty ? "无法打开 Terminal 操作窗口。" : errorText
                        )
                    } else {
                        // `open` exits successfully as soon as it hands the
                        // .command to LaunchServices. Continue watching the
                        // operation file for its own start marker and status.
                        self.monitorTerminalOperation()
                    }
                }
            }
            activeLaunchID = launchID
            activeOperation = operation
            activeProcess = process
            activeStartedAt = Date()
            activeKind = kind
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled],
                reason: "E05 USB 固件备份与校验"
            )
            progress.isIndeterminate = false
            progress.doubleValue = 1
            operationLabel.stringValue = "\(label) · 等待 Terminal 启动"
            logView.string = ""
            appendLog("请按 Terminal 提示输入这台 Mac 的管理员密码。助手会自动读取进度和结果。")
            try process.run()
            startOperationMonitor(launchID: launchID)
            refreshActions()
        } catch {
            if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
            stopOperationMonitor()
            activeProcess = nil
            activeOperation = nil
            activeLaunchID = nil
            activeStartedAt = nil
            installAfterModeSwitch = nil
            showAlert(title: "无法启动刷写", message: error.localizedDescription)
            refreshActions()
        }
    }

    private func createOperation(label: String) throws -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let unique = UUID().uuidString.prefix(6)
        let directory = appSupport
            .appendingPathComponent("operations", isDirectory: true)
            .appendingPathComponent("\(formatter.string(from: Date()))-\(unique)", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let metadata = ["label": label, "started_at": ISO8601DateFormatter().string(from: Date())]
        let data = try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: directory.appendingPathComponent("request.json"))
        return directory
    }

    private func terminalAuthorizationCancelled(operation: URL?, manifest: [String: Any]?) -> Bool {
        guard manifest == nil, let operation else { return false }
        return AssistantSupport.record("status.json", in: operation)?["authorization_cancelled"] as? Bool == true
    }

    private func finishTerminalOperation(launchID: String, fallbackStatus: Int32, message: String) {
        let operation = activeOperation
        var status = fallbackStatus
        var statusMessage = message
        if let operation {
            if let record = AssistantSupport.record("status.json", in: operation) {
                if record["launch_id"] as? String == launchID,
                   let value = (record["launcher_exit_code"] as? NSNumber)?.int32Value {
                    status = value
                    statusMessage = ""
                }
            } else if fileManager.fileExists(atPath: operation.appendingPathComponent("live.log").path) {
                statusMessage = "Terminal 操作进程已结束，但未写入完成标记。请查看日志并保持 USB 连接。"
            }
        }
        finishOperation(status, message: statusMessage)
    }

    private func finishOperation(_ status: Int32, message: String) {
        let operation = activeOperation
        let launchID = activeLaunchID
        updateProgressFromLog()
        let manifest = operation.flatMap { AssistantSupport.manifest(in: $0) }
        let complete = manifest?["complete"] as? Bool == true
        let result = (manifest?["exit_code"] as? NSNumber)?.int32Value ?? status
        let success = status == 0 && result == 0 && complete
        let kind = activeKind
        let switchSource = installAfterModeSwitch
        installAfterModeSwitch = nil
        stopOperationMonitor()
        activeProcess = nil
        activeOperation = nil
        activeLaunchID = nil
        activeStartedAt = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
        progress.isIndeterminate = false
        if success {
            progress.doubleValue = 100
            if kind == .enterROM {
                operationLabel.stringValue = "ROM 身份已确认 · 开始首刷备份"
                appendLog("正常固件已成功切到 ROM，此阶段未写 Flash。")
            } else {
                let rebootReceived = manifest?["reboot_response_received"] as? Bool == true
                if kind == .installRescue {
                    let existed = manifest?["already_installed"] as? Bool == true
                    operationLabel.stringValue = existed ? "相同 R2 已安装 · 已跳过写入" : "R2 启动区读回校验通过 · 待验证正常启动和按键救援"
                    appendLog(existed ? "已确认相同 R2，本次没有发送擦除或编程命令。" : "安装内容完整读回一致。请再确认原界面正常，并实测长按下键进入 ROM。")
                } else {
                    operationLabel.stringValue = rebootReceived ? "校验完成 · 等待设备重新连接" : "校验完成 · 重启响应未确认"
                }
                appendLog(rebootReceived ? "已确认正常重启命令响应。" : "重启命令未得到确认，请查看设备状态。")
            }
        } else if terminalAuthorizationCancelled(operation: operation, manifest: manifest) {
            operationLabel.stringValue = "已取消系统授权 · 设备未写入"
            appendLog("本次管理员授权已取消。")
        } else {
            let outcome = operation.map { AssistantSupport.operationResult(in: $0) }
            operationLabel.stringValue = outcome?.title ?? "操作状态未知"
            if !message.isEmpty { appendLog(message) }
            appendLog("错误码：\(result)。\(outcome?.guidance ?? "请核对本次日志。")")
        }
        if let operation {
            var statusRecord: [String: Any] = [
                "launcher_exit_code": status,
                "helper_exit_code": result,
                "complete": success,
                "authorization_cancelled": terminalAuthorizationCancelled(operation: operation, manifest: manifest),
                "terminal_launch": true,
            ]
            if let launchID { statusRecord["launch_id"] = launchID }
            let statusData = try? JSONSerialization.data(
                withJSONObject: statusRecord,
                options: [.prettyPrinted, .sortedKeys]
            )
            if let statusData {
                try? statusData.write(to: operation.appendingPathComponent("status.json"))
                try? fileManager.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: operation.appendingPathComponent("status.json").path)
            }
        }
        cachedBackup = AssistantSupport.latestVerifiedBackup(in: operationsURL) ?? knownGoodImage
        refreshDevice(force: true)
        refreshActions()
        if success, kind == .enterROM, let source = switchSource {
            let rom = detectDevice()
            guard rom.matchesROMTransition(from: source, record: manifest) else {
                operationLabel.stringValue = "首刷已暂停 · 请核对设备和端口"
                appendLog("原端口上的唯一 ROM 设备未得到确认。请只连接目标徽章，确认后再安装 R2。")
                return
            }
            launchHelper(arguments: ["--install-r2-once", "E05-INSTALL-R2-BOOT-8K"],
                         label: "首次安装 R2 救援层", target: rom, kind: .installRescue)
        }
    }

    private func startOperationMonitor(launchID: String) {
        _ = launchID
        stopOperationMonitor()
        operationTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            self?.monitorTerminalOperation()
        }
        if let operationTimer { RunLoop.main.add(operationTimer, forMode: .common) }
    }

    private func stopOperationMonitor() {
        operationTimer?.invalidate()
        operationTimer = nil
    }

    private func monitorTerminalOperation() {
        guard let operation = activeOperation, let launchID = activeLaunchID else { return }
        let statusURL = operation.appendingPathComponent("status.json")
        if fileManager.fileExists(atPath: statusURL.path),
           let record = AssistantSupport.record("status.json", in: operation),
           record["launch_id"] as? String == launchID,
           let status = (record["launcher_exit_code"] as? NSNumber)?.int32Value {
            activeProcess = nil
            finishTerminalOperation(launchID: launchID, fallbackStatus: status, message: "")
            return
        }
        // `open` commonly exits before Terminal even starts the script. Treat
        // that only as an indeterminate launch, and leave the operation active
        // until the command writes its own launch ID or a status file.
        if activeProcess == nil,
           let launchLog = try? String(contentsOf: operation.appendingPathComponent("launch.log"), encoding: .utf8),
           launchLog.contains("E05_OPERATION_LAUNCH_REQUESTED"),
           let liveLog = try? String(contentsOf: operation.appendingPathComponent("live.log"), encoding: .utf8),
           !liveLog.contains("E05_OPERATION_STARTED"),
           let started = activeStartedAt, Date().timeIntervalSince(started) > 6 {
            if operationLabel.stringValue.contains("等待 Terminal") {
                operationLabel.stringValue = "Terminal 未确认启动 · 请关闭本次窗口后重试"
                appendLog("6 秒内没有收到 Terminal 启动标记。设备操作尚未开始；可关闭 App 后重新打开再试。")
            }
        }
        // Terminal always writes status in its EXIT traps. The watchdog only
        // covers a Terminal-app crash where a sudo child may still be running.
        guard let started = activeStartedAt, Date().timeIntervalSince(started) > 1800,
              let log = try? String(contentsOf: operation.appendingPathComponent("live.log"), encoding: .utf8),
              log.contains("E05_OPERATION_STARTED") else { return }
        appendLog("等待超过 30 分钟仍无完成标记；为保护设备，App 未中断 Terminal 中可能仍在运行的 USB 操作。")
    }

    private func updateProgressFromLog() {
        guard let operation = activeOperation else { return }
        let log = operation.appendingPathComponent("live.log")
        guard let data = try? Data(contentsOf: log), let text = String(data: data, encoding: .utf8) else { return }
        if logView.string != text {
            logView.string = text
            logView.scrollToEndOfDocument(nil)
        }
        if let (value, title) = AssistantSupport.progress(in: text, manifest: AssistantSupport.manifest(in: operation)) {
            setProgress(value, title)
        }
    }

    private func setProgress(_ value: Double, _ text: String) {
        if activeProcess != nil || activeOperation != nil {
            progress.doubleValue = max(progress.doubleValue, value)
            operationLabel.stringValue = text
        }
    }

    private func appendLog(_ text: String) {
        if logView.string == "日志会显示在这里。\n" { logView.string = "" }
        logView.string += text + "\n"
        logView.scrollToEndOfDocument(nil)
    }

    private func sha256(_ url: URL) throws -> String {
        try AssistantSupport.sha256(url)
    }

    private func shellQuote(_ value: String) -> String {
        AssistantSupport.shellQuote(value)
    }

    private func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "知道了")
        alert.runModal()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
