import AppKit
import ApplicationServices
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Swallows ⌃⌥-clicks and ⌃⌥-drags while recording and reports where they went, so marking something never presses
/// it. Needs Accessibility access, like pasting. All points are global with a top-left origin (Core Graphics).
@MainActor
final class PointerTap {
    /// A ⌃⌥ mouse-down: a click or the start of a drawing.
    var onBegin: (() -> Void)?
    /// The drawing so far, each time the mouse moves.
    var onDraw: (([CGPoint]) -> Void)?
    /// The mouse was let go: one point for a click, more for a drawing.
    var onEnd: (([CGPoint]) -> Void)?

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    /// Points since a swallowed ⌃⌥ mouse-down; its drags and mouse-up go too, even if the keys are let go first.
    /// Empty when no such press is under way.
    private var stroke: [CGPoint] = []
    /// A press that strays less than this from where it began is a click.
    private static let clickSlop: CGFloat = 6
    private var isDrawing = false

    var isRunning: Bool { tap != nil }

    /// False when macOS refuses the tap, which happens without Accessibility access.
    func start() -> Bool {
        guard tap == nil else { return true }
        let types: [CGEventType] = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: pointerTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.source = source
        return true
    }

    func stop() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(tap)
        self.tap = nil
        source = nil
        stroke = []
        isDrawing = false
    }

    /// Ends the press under way, if any, as if the mouse had been let go.
    func finishStroke() {
        guard let start = stroke.first else { return }
        let points = isDrawing ? stroke : [start]
        stroke = []
        isDrawing = false
        onEnd?(points)
    }

    /// True swallows the event.
    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        case .leftMouseDown:
            // A mouse-up missed while the tap was disabled.
            finishStroke()
            let modifiers = event.flags.intersection([.maskControl, .maskAlternate, .maskCommand, .maskShift])
            guard modifiers == [.maskControl, .maskAlternate] else { return false }
            stroke = [event.location]
            onBegin?()
            return true
        case .leftMouseDragged:
            guard let start = stroke.first else { return false }
            let point = event.location
            stroke.append(point)
            if hypot(point.x - start.x, point.y - start.y) >= Self.clickSlop { isDrawing = true }
            if isDrawing { onDraw?(stroke) }
            return true
        case .leftMouseUp:
            guard !stroke.isEmpty else { return false }
            finishStroke()
            return true
        default:
            return false
        }
    }
}

/// The tap's run loop source is on the main run loop, so this runs on the main thread.
private func pointerTapCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<PointerTap>.fromOpaque(userInfo).takeUnretainedValue()
    let swallow = MainActor.assumeIsolated { tap.handle(type, event) }
    return swallow ? nil : Unmanaged.passUnretained(event)
}

/// What a ⌃⌥-click or ⌃⌥-drawing marks, captured with the mark on it, and a line saying what that is.
enum PointerCapture {
    struct Shot {
        /// The captured window or display, AppKit coordinates, for the flight into the pill.
        let rect: CGRect
        /// Nil for a whole display.
        let appName: String?
        /// What the mark is on, e.g. `button "Save changes" in Safari, http://localhost:3000/settings`.
        let pointer: String
    }

    /// Writes the marked picture to `url` as PNG: the window under a click (one point), or the window a drawing is on.
    /// A drawing that isn't on a single window gets its whole display. Nil when there is nothing to capture.
    @MainActor
    static func capture(_ stroke: [CGPoint], to url: URL) async -> Shot? {
        guard let start = stroke.first else { return nil }
        guard stroke.count > 1 else { return await captureClick(at: start, to: url) }
        let path = inkPath(through: stroke)
        let center = CGPoint(x: path.boundingBox.midX, y: path.boundingBox.midY)
        guard let window = window(under: stroke, center: center) else {
            return await captureDisplay(at: center, ink: path, to: url)
        }
        let pid = window.pid
        let lookup = Task.detached(priority: .userInitiated) { element(at: center, pid: pid) }
        let image = await image(of: window, at: url)
        // A drawing can circle several things, so it names the page but not one element.
        let page = Element(kind: nil, label: nil, frame: nil, url: await lookup.value?.url)
        guard let image, let marked = stroked(path, on: image, covering: window.bounds), write(marked, to: url) else { return nil }
        return Shot(
            rect: appKitRect(window.bounds),
            appName: window.appName,
            pointer: describe(page, appName: window.appName, windowTitle: window.title)
        )
    }

    @MainActor
    private static func captureClick(at point: CGPoint, to url: URL) async -> Shot? {
        guard let window = visibleWindows().first(where: { $0.bounds.contains(point) }) else { return nil }
        let pid = window.pid
        let lookup = Task.detached(priority: .userInitiated) { element(at: point, pid: pid) }
        let image = await image(of: window, at: url)
        let element = await lookup.value
        let path = clickMark(at: point, element: element?.frame, in: window.bounds)
        guard let image, let marked = stroked(path, on: image, covering: window.bounds), write(marked, to: url) else { return nil }
        return Shot(
            rect: appKitRect(window.bounds),
            appName: window.appName,
            pointer: describe(element, appName: window.appName, windowTitle: window.title)
        )
    }

    /// ScreenCaptureKit rather than `screencapture`, because it can leave out Tack's pill and live ink.
    @MainActor
    private static func captureDisplay(at point: CGPoint, ink: CGPath, to url: URL) async -> Shot? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { CGDisplayBounds($0.displayID).contains(point) }) else { return nil }
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let own = content.applications.filter { $0.processID == ownPID }
            let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
            let configuration = SCStreamConfiguration()
            configuration.width = Int(filter.contentRect.width * CGFloat(filter.pointPixelScale))
            configuration.height = Int(filter.contentRect.height * CGFloat(filter.pointPixelScale))
            configuration.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            let bounds = CGDisplayBounds(display.displayID)
            guard let marked = stroked(ink, on: image, covering: bounds), write(marked, to: url) else { return nil }
            return Shot(rect: appKitRect(bounds), appName: nil, pointer: "the marked spot on the screen")
        } catch {
            NSLog("Tack: could not capture the display: \(error.localizedDescription)")
            return nil
        }
    }

    /// Captures the window alone, whatever is on top of it, using `url` as the scratch file.
    private static func image(of window: Window, at url: URL) async -> CGImage? {
        await run("/usr/sbin/screencapture", ["-x", "-o", "-l", String(window.id), url.path])
        defer { try? FileManager.default.removeItem(at: url) }
        return loadImage(url)
    }

    // MARK: Window

    private struct Window {
        let id: CGWindowID
        let pid: pid_t
        /// Top-left origin (Core Graphics).
        let bounds: CGRect
        let appName: String
        let title: String?
    }

    /// Ordinary windows on screen, front to back, without Tack's own, such as the pill.
    private static func visibleWindows() -> [Window] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return infos.compactMap { info in
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsInfo),
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0
            else { return nil }
            let appName = info[kCGWindowOwnerName as String] as? String
                ?? NSRunningApplication(processIdentifier: pid)?.localizedName ?? "an app"
            return Window(id: id, pid: pid, bounds: bounds, appName: appName, title: info[kCGWindowName as String] as? String)
        }
    }

    /// The one window a drawing is on. Circling something at a window's edge may stray a little outside it.
    private static func window(under stroke: [CGPoint], center: CGPoint) -> Window? {
        let windows = visibleWindows()
        guard let window = windows.first(where: { $0.bounds.contains(center) }) else { return nil }
        let reach = window.bounds.insetBy(dx: -24, dy: -24)
        let isOnWindow = stroke.allSatisfy { point in
            guard window.bounds.contains(point) else { return reach.contains(point) }
            return windows.first { $0.bounds.contains(point) }?.id == window.id
        }
        return isOnWindow ? window : nil
    }

    // MARK: Accessibility

    private struct Element {
        /// Plain English, e.g. "button", "link", "text"; nil for containers that say nothing.
        let kind: String?
        let label: String?
        /// Top-left origin (Core Graphics).
        let frame: CGRect?
        let url: String?
    }

    /// Roles worth naming instead of the text or image inside them.
    private static let controlRoles: Set<String> = [
        "AXButton", "AXLink", "AXMenuItem", "AXMenuButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton",
        "AXTextField", "AXTextArea", "AXComboBox", "AXSlider", "AXIncrementor", "AXDisclosureTriangle", "AXCell",
        "AXHeading",
    ]
    /// Roles that are layout, not something one points at.
    private static let containerRoles: Set<String> = [
        "AXGroup", "AXScrollArea", "AXSplitGroup", "AXWebArea", "AXWindow", "AXLayoutArea", "AXLayoutItem",
        "AXUnknown", "AXApplication", "AXList", "AXOutline", "AXTable", "AXBrowser", "AXSplitter", "AXToolbar",
    ]

    /// Chrome and Electron apps build their page tree only once something asks for it, so a first look can find
    /// nothing but layout. Looks again for up to half a second before settling for that.
    private static func element(at point: CGPoint, pid: pid_t) -> Element? {
        var found: Element?
        for attempt in 0..<4 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.15) }
            found = hitTest(point, pid: pid) ?? found
            if let found, found.kind != nil || found.label != nil || found.url != nil { break }
        }
        return found
    }

    /// Blocking Accessibility calls, each capped at a quarter second so a hung app can't stall the capture.
    private static func hitTest(_ point: CGPoint, pid: pid_t) -> Element? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success, let hit else { return nil }

        var ancestors = [hit]
        while ancestors.count < 4, let parent: AXUIElement = attribute(ancestors[ancestors.count - 1], kAXParentAttribute) {
            ancestors.append(parent)
        }
        let target = ancestors.first { role(of: $0).map(controlRoles.contains) ?? false } ?? hit
        let targetRole = role(of: target) ?? ""
        let label = label(of: target) ?? label(of: hit) ?? childText(of: target)
        let kind = containerRoles.contains(targetRole) ? nil : kind(of: targetRole)
        return Element(kind: kind, label: label, frame: frame(of: target), url: pageURL(above: hit))
    }

    private static func role(of element: AXUIElement) -> String? {
        AXUIElementSetMessagingTimeout(element, 0.25)
        return attribute(element, kAXRoleAttribute)
    }

    /// "AXPopUpButton" → "pop up button", with a few names made friendlier.
    private static func kind(of role: String) -> String? {
        guard role.hasPrefix("AX"), role.count > 2 else { return nil }
        var words: [String] = []
        for character in role.dropFirst(2) {
            if character.isUppercase || words.isEmpty { words.append("") }
            words[words.count - 1].append(character)
        }
        let name = words.joined(separator: " ").lowercased()
        return ["static text": "text", "check box": "checkbox", "pop up button": "pop-up button"][name] ?? name
    }

    /// The page or window title would only repeat the address or window name that ends the line.
    private static func label(of element: AXUIElement) -> String? {
        let role = role(of: element)
        guard role != "AXWebArea", role != kAXWindowRole else { return nil }
        var names = [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute]
        // The screenshot shows a field's value anyway; macOS hides passwords, but don't even ask.
        if (attribute(element, kAXSubroleAttribute) as String?) != kAXSecureTextFieldSubrole { names.append(kAXValueAttribute) }
        names.append(kAXHelpAttribute)
        for name in names {
            if let text: String = attribute(element, name), let label = tidy(text) { return label }
        }
        return nil
    }

    /// Web buttons, links and headings often carry their words in a text child rather than a title.
    private static func childText(of element: AXUIElement) -> String? {
        let children: [AXUIElement] = attribute(element, kAXChildrenAttribute) ?? []
        for child in children.prefix(5) where role(of: child) == kAXStaticTextRole {
            if let text: String = attribute(child, kAXValueAttribute), let label = tidy(text) { return label }
        }
        return nil
    }

    /// One line, at most 80 characters.
    private static func tidy(_ text: String) -> String? {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !line.isEmpty else { return nil }
        return line.count > 80 ? String(line.prefix(79)) + "…" : line
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        guard let position: AXValue = attribute(element, kAXPositionAttribute),
              let size: AXValue = attribute(element, kAXSizeAttribute)
        else { return nil }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(position, .cgPoint, &origin), AXValueGetValue(size, .cgSize, &extent) else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    /// The address of the web page containing `element`, from the browser's web area.
    private static func pageURL(above element: AXUIElement) -> String? {
        var current: AXUIElement? = element
        for _ in 0..<40 {
            guard let element = current else { return nil }
            if role(of: element) == "AXWebArea" {
                guard let url: URL = attribute(element, kAXURLAttribute),
                      ["http", "https", "file"].contains(url.scheme?.lowercased() ?? "")
                else { return nil }
                return url.absoluteString
            }
            current = attribute(element, kAXParentAttribute)
        }
        return nil
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    /// `button "Save changes" in Safari, http://localhost:3000/settings`; the window title stands in for the address
    /// outside browsers.
    private static func describe(_ element: Element?, appName: String, windowTitle: String?) -> String {
        let what = switch (element?.kind, element?.label) {
        case let (kind?, label?): "\(kind) \"\(label)\""
        case let (nil, label?): "\"\(label)\""
        case let (kind?, nil): kind
        case (nil, nil): "the marked spot"
        }
        if let url = element?.url { return "\(what) in \(appName), \(url)" }
        if let title = windowTitle.flatMap(tidy), title != appName { return "\(what) in \(appName), window \"\(title)\"" }
        return "\(what) in \(appName)"
    }

    // MARK: Picture

    /// White under red, so a mark shows on any background. Widths are in screen points.
    static let inkStrokes: [(color: NSColor, width: CGFloat)] = [(.white, 6.3), (.systemRed, 3)]

    /// A smooth line through the points the mouse passed.
    static func inkPath(through points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first, let last = points.last else { return path }
        path.move(to: first)
        for (point, next) in zip(points.dropFirst(), points.dropFirst(2)) {
            path.addQuadCurve(to: CGPoint(x: (point.x + next.x) / 2, y: (point.y + next.y) / 2), control: point)
        }
        path.addLine(to: last)
        return path
    }

    /// Outlines the clicked element, or rings the click when the element is unknown or most of the window.
    private static func clickMark(at point: CGPoint, element: CGRect?, in window: CGRect) -> CGPath {
        if let element, element.contains(point), element.width >= 4, element.height >= 4,
           element.width <= window.width * 0.6, element.height <= window.height * 0.5 {
            return CGPath(roundedRect: element.insetBy(dx: -4, dy: -4), cornerWidth: 6, cornerHeight: 6, transform: nil)
        }
        return CGPath(ellipseIn: CGRect(x: point.x - 16, y: point.y - 16, width: 32, height: 32), transform: nil)
    }

    /// Draws `path`, in screen coordinates, on a picture of the part of the screen in `area`.
    private static func stroked(_ path: CGPath, on image: CGImage, covering area: CGRect) -> CGImage? {
        let scale = CGFloat(image.width) / area.width
        let size = CGSize(width: image.width, height: image.height)
        let space = image.colorSpace?.model == .rgb ? image.colorSpace! : CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(origin: .zero, size: size))
        // Screen points, top-left origin.
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: scale, y: -scale)
        context.translateBy(x: -area.minX, y: -area.minY)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for stroke in inkStrokes {
            context.addPath(path)
            context.setStrokeColor(stroke.color.cgColor)
            context.setLineWidth(stroke.width)
            context.strokePath()
        }
        return context.makeImage()
    }

    private static func loadImage(_ url: URL) -> CGImage? {
        // Read whole: ImageIO otherwise decodes from the file when the image is drawn, and by then it is gone.
        guard let data = try? Data(contentsOf: url), let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private static func write(_ image: CGImage, to url: URL) -> Bool {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination)
    }

    private static func appKitRect(_ rect: CGRect) -> CGRect {
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        return CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    private static func run(_ executable: String, _ arguments: [String]) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.terminationHandler = { _ in continuation.resume() }
            do {
                try process.run()
            } catch {
                NSLog("Tack: screencapture failed to launch: \(error.localizedDescription)")
                continuation.resume()
            }
        }
    }
}
