import AppKit

/// One node in the automatic-snap hierarchy. Rectangles are expressed in
/// whichever coordinate space owns the policy (CG for AX results, view-local
/// points for interaction); containment and area comparisons are space-agnostic.
struct AutoSnapNode: Sendable {
    let rect: CGRect
    let name: String
    let children: [AutoSnapNode]

    init(rect: CGRect, name: String, children: [AutoSnapNode] = []) {
        self.rect = rect
        self.name = name
        self.children = children
    }
}

/// Value-semantic hit-testing for hierarchical window suction.
///
/// Hover only chooses a new root after the pointer leaves the current node.
/// Descending into a child is always explicit (wheel or `]`), which prevents
/// asynchronous AX results from making the highlighted rectangle jump.
struct AutoSnapPolicy {
    private(set) var roots: [AutoSnapNode]
    private var path: [Int] = []

    init(roots: [AutoSnapNode]) {
        self.roots = roots
    }

    var current: AutoSnapNode? {
        node(at: path)
    }

    var depth: Int {
        path.count
    }

    var currentRootIndex: Int? {
        path.first
    }

    var flattened: [AutoSnapNode] {
        roots.flatMap(Self.flatten)
    }

    /// Keeps the current node while the pointer remains inside it. Otherwise
    /// falls back to the topmost CG window under the pointer, never implicitly
    /// selecting a child.
    @discardableResult
    mutating func hover(at point: CGPoint) -> AutoSnapNode? {
        if let current, current.rect.contains(point) {
            return current
        }
        if let index = roots.firstIndex(where: { $0.rect.contains(point) }) {
            path = [index]
        } else {
            path = []
        }
        return current
    }

    /// Installs an asynchronously loaded hierarchy without changing the
    /// selected path while it is still valid and contains the pointer.
    mutating func replaceRoot(at index: Int, with root: AutoSnapNode, at point: CGPoint) {
        guard roots.indices.contains(index) else { return }
        roots[index] = root
        if node(at: path) == nil {
            path = path.first == index ? [index] : []
        }
        if let current, !current.rect.contains(point) {
            hover(at: point)
        }
    }

    /// Selects the smallest valid direct child under the pointer. Children
    /// outside their container, or with an identical/larger frame, are ignored.
    @discardableResult
    mutating func descend(at point: CGPoint) -> AutoSnapNode? {
        guard hover(at: point) != nil, let parent = current else { return nil }
        let matches = parent.children.enumerated().filter { _, child in
            child.rect.width >= 3 && child.rect.height >= 3
                && parent.rect.contains(child.rect)
                && child.rect.width * child.rect.height < parent.rect.width * parent.rect.height
                && child.rect.contains(point)
        }
        guard let match = matches.min(by: {
            $0.element.rect.width * $0.element.rect.height < $1.element.rect.width * $1.element.rect.height
        }) else { return current }
        path.append(match.offset)
        return current
    }

    /// Returns to the parent level. At root level this is intentionally a
    /// no-op so repeated wheel events do not clear the preview.
    @discardableResult
    mutating func ascend(at point: CGPoint) -> AutoSnapNode? {
        guard hover(at: point) != nil else { return nil }
        if path.count > 1 {
            path.removeLast()
        }
        return current
    }

    private func node(at path: [Int]) -> AutoSnapNode? {
        guard let first = path.first, roots.indices.contains(first) else { return nil }
        var node = roots[first]
        for index in path.dropFirst() {
            guard node.children.indices.contains(index) else { return nil }
            node = node.children[index]
        }
        return node
    }

    private static func flatten(_ root: AutoSnapNode) -> [AutoSnapNode] {
        [root] + root.children.flatMap(flatten)
    }
}

/// One on-screen window's frame, for magnet suction during selection.
struct WindowCandidate {
    /// CG global coordinates (origin: top-left of primary, y down).
    let frameCG: CGRect
    let ownerPID: pid_t
    let ownerName: String
}

/// Enumerates on-screen window geometry via CGWindowList (design
/// doc §3-D5 and §6.3).
///
/// Window bounds are visible without the Screen Recording grant (only
/// window *names* are redacted), so suction candidates can be built
/// unconditionally.
enum WindowGeometry {
    /// Returns an AX hierarchy for a CG window candidate, or nil when
    /// Accessibility permission is unavailable or the AX window cannot be
    /// matched reliably. This method never prompts for permission.
    static func accessibilityHierarchy(
        for candidate: WindowCandidate,
        maxDepth: Int = 6,
    ) -> AutoSnapNode? {
        guard maxDepth > 0, AXIsProcessTrustedWithOptions(nil) else { return nil }
        let application = AXUIElementCreateApplication(candidate.ownerPID)
        guard let windows: [AXUIElement] = axAttribute(kAXWindowsAttribute, of: application) else {
            return nil
        }
        var bestMatch: AXUIElement?
        var bestScore: CGFloat = 0
        for window in windows {
            guard let frame = axFrame(of: window) else { continue }
            let intersection = frame.intersection(candidate.frameCG)
            guard !intersection.isNull, !intersection.isEmpty else { continue }
            let intersectionArea = intersection.width * intersection.height
            let unionArea = frame.width * frame.height
                + candidate.frameCG.width * candidate.frameCG.height - intersectionArea
            let score = intersectionArea / unionArea
            if score > bestScore {
                bestScore = score
                bestMatch = window
            }
        }
        // A high IoU avoids attaching controls from another same-sized window
        // when an application owns several windows.
        guard bestScore >= 0.9, let window = bestMatch else { return nil }
        var budget = 400
        let children = axChildren(
            of: window,
            ownerName: candidate.ownerName,
            parentFrame: candidate.frameCG,
            depth: maxDepth,
            budget: &budget,
        )
        return AutoSnapNode(rect: candidate.frameCG, name: candidate.ownerName, children: children)
    }

    private static func axChildren(
        of element: AXUIElement,
        ownerName: String,
        parentFrame: CGRect,
        depth: Int,
        budget: inout Int,
    ) -> [AutoSnapNode] {
        guard depth > 0, budget > 0,
              let elements: [AXUIElement] = axAttribute(kAXChildrenAttribute, of: element)
        else { return [] }
        var result: [AutoSnapNode] = []
        for child in elements {
            guard budget > 0 else { break }
            budget -= 1
            guard let frame = axFrame(of: child), isUsable(frame),
                  parentFrame.insetBy(dx: -1, dy: -1).contains(frame),
                  frame.width * frame.height < parentFrame.width * parentFrame.height,
                  !result.contains(where: { $0.rect.equalTo(frame) })
            else { continue }
            let role: String = axAttribute(kAXRoleDescriptionAttribute, of: child)
                ?? axAttribute(kAXRoleAttribute, of: child)
                ?? "区域"
            let children = axChildren(
                of: child,
                ownerName: ownerName,
                parentFrame: frame,
                depth: depth - 1,
                budget: &budget,
            )
            result.append(AutoSnapNode(
                rect: frame,
                name: "\(ownerName) · \(role)",
                children: children,
            ))
        }
        return result
    }

    private static func isUsable(_ frame: CGRect) -> Bool {
        frame.width >= 12 && frame.height >= 12
            && frame.minX.isFinite && frame.minY.isFinite
            && frame.width.isFinite && frame.height.isFinite
            && !frame.isNull && !frame.isInfinite
    }

    private static func axFrame(of element: AXUIElement) -> CGRect? {
        guard let positionValue: AXValue = axAttribute(kAXPositionAttribute, of: element),
              let sizeValue: AXValue = axAttribute(kAXSizeAttribute, of: element)
        else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue, .cgPoint, &position),
              AXValueGetValue(sizeValue, .cgSize, &size)
        else { return nil }
        let frame = CGRect(origin: position, size: size).standardized
        return isUsable(frame) ? frame : nil
    }

    private static func axAttribute<T>(_ attribute: String, of element: AXUIElement) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? T
    }

    /// On-screen windows that make sensible suction targets,
    /// front-to-back (CGWindowList order IS z-order). System chrome
    /// and our own windows are excluded.
    ///
    /// Layer policy: CGWindowList layers are the raw window-level
    /// numbers, so status-item popovers (NSPopover panels pinned at
    /// statusBar level, CGWindowList layer 25) sit in the same layer
    /// as the status-bar chrome they hang off. The chrome must be
    /// filtered by OWNER, not by layer — status items are hosted by
    /// Control Center, the menu bar by Window Server, the Dock by the
    /// Dock process — because blacklisting layer 25 killed exactly the
    /// status-item popovers we want to suck onto (verified empirically:
    /// live AuraBar/PandoraBar popovers all report layer 25). The
    /// ≥10 000 cap drops screen-saver strata and the weird 2^31-ish
    /// backstop entries.
    static func magnetCandidates() -> [WindowCandidate] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[CFString: Any]] else {
            return []
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let excludedOwners: Set = [
            "Window Server", "Dock", "Control Center", "Notification Center", "Spotlight", "Siri",
        ]
        return list.compactMap { info in
            guard let layer = info[kCGWindowLayer] as? Int,
                  layer >= 0, layer < 10000,
                  let bounds = info[kCGWindowBounds] as? [String: CGFloat],
                  let pid = info[kCGWindowOwnerPID] as? pid_t,
                  pid != ownPID,
                  let alpha = info[kCGWindowAlpha] as? Double, alpha > 0
            else {
                return nil
            }
            let ownerName = info[kCGWindowOwnerName] as? String ?? ""
            guard !excludedOwners.contains(ownerName) else { return nil }
            let frame = CGRect(
                x: bounds["X"] ?? 0,
                y: bounds["Y"] ?? 0,
                width: bounds["Width"] ?? 0,
                height: bounds["Height"] ?? 0,
            )
            // Skip tiny/implausible windows (menu extras, widgets).
            guard frame.width >= 50, frame.height >= 50 else { return nil }
            return WindowCandidate(
                frameCG: frame,
                ownerPID: pid,
                ownerName: ownerName,
            )
        }
    }
}
