import CoreGraphics
import Foundation
import Just

/// Translates renderer input into trusted events within a single Just host task.
nonisolated final class JustPageInput {
    private unowned let page: JustPageHost
    @HWeakRef private var mouseHover: HNode?
    private var drag: (node: HNode, point: CGPoint)?
    private var editing: Set<UUID> = []
    private var capturingLink = false
    private var activatedLink: (url: String, target: String)?

    init(page: JustPageHost) { self.page = page }

    func captureLink(_ url: String, target: String) -> Bool {
        guard capturingLink else { return false }
        activatedLink = (url, target)
        return true
    }

    func tap(_ node: HNode, at point: CGPoint) -> PageTapOutcome {
        defer { page.finishHostTask() }
        page.frameHost?.prepareInput(at: node)
        let chain = ancestors(of: node)
        let point = rounded(point)
        mouse(.pointer, "pointerover", at: node, point, pressed: true)
        for ancestor in chain.reversed() {
            mouse(.pointer, "pointerenter", at: ancestor, point, pressed: true, boundary: true)
        }
        let pointerAllowed = mouse(.pointer, "pointerdown", at: node, point, pressed: true)
        let touchStart = touch("touchstart", at: node, point, active: true)
        mouse(.pointer, "pointerup", at: node, point)
        mouse(.pointer, "pointerout", at: node, point)
        for ancestor in chain {
            mouse(.pointer, "pointerleave", at: ancestor, point, boundary: true)
        }
        let touchEnd = touch("touchend", at: node, point, active: false)
        guard touchStart && touchEnd else {
            return PageTapOutcome(allowsHostDefault: false, link: nil)
        }

        let previous = mouseHover.flatMap { hnode(host: $0.host.justOwnerDocument) == page.config.document && $0.parent != nil ? $0 : nil }
        if previous != node {
            let previousChain = previous.map { ancestors(of: $0) } ?? []
            if let previous {
                mouse(.mouse, "mouseout", at: previous, point, relatedTarget: node)
                for ancestor in previousChain where !chain.contains(where: { $0 == ancestor }) {
                    mouse(.mouse, "mouseleave", at: ancestor, point, boundary: true, relatedTarget: node)
                }
            }
            mouse(.mouse, "mouseover", at: node, point, relatedTarget: previous)
            for ancestor in chain.reversed() where !previousChain.contains(where: { $0 == ancestor }) {
                mouse(.mouse, "mouseenter", at: ancestor, point, boundary: true, relatedTarget: previous)
            }
        }
        mouseHover = node
        mouse(.mouse, "mousemove", at: node, point)
        if pointerAllowed {
            mouse(.mouse, "mousedown", at: node, point, pressed: true)
            mouse(.mouse, "mouseup", at: node, point)
        }

        activatedLink = nil
        capturingLink = true
        let allowed = mouse(.pointer, "click", at: node, point)
        capturingLink = false
        let link = activatedLink
        activatedLink = nil
        return PageTapOutcome(allowsHostDefault: allowed, link: link?.url, linkTarget: link?.target ?? "")
    }

    func dragTouch(_ node: HNode, phase: Int, at point: CGPoint) {
        let point = rounded(point)
        if phase == 0 { drag = (node, point); page.frameHost?.prepareInput(at: node) }
        guard (0...3).contains(phase), let current = drag else { return }
        let active = phase < 2
        drag = active ? (current.node, point) : nil
        let pointerType = ["pointerdown", "pointermove", "pointerup", "pointercancel"][phase]
        let touchType = ["touchstart", "touchmove", "touchend", "touchcancel"][phase]
        let motion = CGPoint(x: point.x - current.point.x, y: point.y - current.point.y)
        mouse(.pointer, pointerType, at: current.node, point, pressed: active,
              movement: motion, button: phase == 1 ? -1 : 0, cancelable: phase != 3)
        touch(touchType, at: current.node, point, active: active, cancelable: phase != 3)
        page.finishHostTask()
    }

    @discardableResult
    func edit(_ node: HNode, key: String?, code: String?, data: String?, inputType: String?, value: String?, selectionAfterEdit: NSRange? = nil) -> Bool {
        defer { page.finishHostTask() }
        page.frameHost?.prepareInput(at: node)
        guard key != nil || data != nil || inputType != nil else {
            if let value { page.setUserValue(value, for: node, selectionAfterEdit: selectionAfterEdit) }
            page.dispatch(JustHostEvent(.event, "input", bubbles: true, composed: true), at: node)
            page.dispatch(JustHostEvent(.event, "change", bubbles: true), at: node)
            return true
        }
        let key = key ?? ""
        var allowed = key.isEmpty || keyDown(node, key: key, code: code ?? "")
        if allowed {
            var event = JustHostEvent(.input, "beforeinput", bubbles: true, cancelable: true, composed: true)
            event.data = data
            event.inputType = inputType ?? (data == nil ? "" : "insertText")
            allowed = page.dispatch(event, at: node)
            if allowed {
                if let value { page.setUserValue(value, for: node, selectionAfterEdit: selectionAfterEdit) }
                editing.insert(node.id)
                event.type = "input"
                event.cancelable = false
                page.dispatch(event, at: node)
            }
        }
        if !key.isEmpty { keyboard("keyup", at: node, key: key, code: code ?? "") }
        return allowed
    }

    func focus(_ node: HNode, focused: Bool) {
        guard page.isOpen else { return }
        page.frameHost?.prepareInput(at: node)
        // A field in a frame: its own realm's, or its wrapper would be the page's and its scripts read other state.
        guard let context = page.frameHost?.contextOwning(node) ?? page.context else { return }
        if focused {
            if let previous = hnode(host: context.focusedNode), previous != node { endEdit(previous) }
            context.hostFocusChanged(to: node.host)
        } else if hnode(host: context.focusedNode) == node {
            endEdit(node)
            context.hostFocusChanged(to: nil)
        }
        page.finishHostTask()
    }

    func endEdit(_ node: HNode) {
        if editing.remove(node.id) != nil {
            page.dispatch(JustHostEvent(.event, "change", bubbles: true), at: node)
        }
    }

    func implicitSubmit(_ node: HNode) -> String {
        defer { page.finishHostTask() }
        defer { keyboard("keyup", at: node, key: "Enter", code: "Enter") }
        guard keyDown(node, key: "Enter", code: "Enter") else { return "prevented" }
        return (page.frameHost?.contextOwning(node) ?? page.context)?.implicitlySubmitForm(for: node.host).rawValue ?? "none"
    }

    private func keyDown(_ node: HNode, key: String, code: String) -> Bool {
        guard keyboard("keydown", at: node, key: key, code: code) else { return false }
        guard key == "Enter" || key.utf16.count == 1 else { return true }
        return keyboard("keypress", at: node, key: key, code: code)
    }

    @discardableResult
    private func keyboard(_ type: String, at node: HNode, key: String, code: String) -> Bool {
        var event = JustHostEvent(.keyboard, type, bubbles: true, cancelable: type != "keyup", composed: true)
        event.key = key
        event.code = code
        let keyCode: UInt32
        switch key {
        case "Backspace": keyCode = 8
        case "Tab": keyCode = 9
        case "Enter": keyCode = 13
        case "Escape": keyCode = 27
        default: keyCode = key.utf16.count == 1 ? UInt32(key.uppercased().utf16.first ?? 0) : 0
        }
        event.keyCode = keyCode
        if type == "keypress" {
            event.charCode = key == "Enter" ? 13 : UInt32(key.utf16.first ?? 0)
            event.keyCode = event.charCode
        }
        return page.dispatch(event, at: node)
    }

    private func ancestors(of node: HNode) -> [HNode] {
        var list: [HNode] = []
        var next: HNode? = node
        while let current = next, current.nodeType == .element {
            list.append(current)
            next = current.parent
        }
        return list
    }

    private func rounded(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x.isFinite ? floor(point.x + 0.5) : 0, y: point.y.isFinite ? floor(point.y + 0.5) : 0)
    }

    @discardableResult
    private func mouse(_ kind: JustHostEvent.Kind, _ type: String, at node: HNode, _ point: CGPoint,
                       pressed: Bool = false, boundary: Bool = false, relatedTarget: HNode? = nil,
                       movement: CGPoint = .zero, button: Int16 = 0, cancelable: Bool = true) -> Bool {
        var event = JustHostEvent(kind, type, bubbles: !boundary, cancelable: !boundary && cancelable, composed: !boundary)
        event.clientX = point.x
        event.clientY = point.y
        event.screenX = point.x
        event.screenY = point.y
        event.movementX = movement.x
        event.movementY = movement.y
        event.button = button
        event.buttons = pressed ? 1 : 0
        if type == "mousedown" || type == "mouseup" || type == "click" { event.detail = 1 }
        if kind == .pointer {
            event.pointerId = 1
            event.pointerType = "touch"
            event.isPrimary = true
            event.pressure = pressed ? 0.5 : 0
        }
        return page.dispatch(event, at: node, relatedTarget: relatedTarget)
    }

    @discardableResult
    private func touch(_ type: String, at node: HNode, _ point: CGPoint, active: Bool, cancelable: Bool = true) -> Bool {
        var touch = JustHostTouch(identifier: 1, clientX: point.x, clientY: point.y)
        if let viewport = page.context?.window.viewport {
            touch.pageX += viewport.scrollX
            touch.pageY += viewport.scrollY
        }
        touch.radiusX = 1
        touch.radiusY = 1
        touch.force = active ? 0.5 : 0
        var event = JustHostEvent(.touch, type, bubbles: true, cancelable: cancelable, composed: true)
        event.changedTouches = [touch]
        if active {
            event.touches = [touch]
            event.targetTouches = [touch]
        }
        return page.dispatch(event, at: node)
    }
}
