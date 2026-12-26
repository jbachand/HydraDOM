// HydraTextEditing.swift
// Text entry with HydraDOM on (a social site / a search site "inputs won't let me type", 2026-10-18).
//
// HydraDOM paints form controls into its display list, so there was no native view to type into:
// a tap focused the element in the page and nothing raised the keyboard. While a text control
// (`<input>` text-like, `<textarea>`) is focused, `HydraTextEditor` puts one native
// `UITextField` / `UITextView` over its content box — opaque, in the colour behind the control, so
// the painted value and placeholder under it are covered — and feeds edits to the engine exactly as
// the UIKit renderer's fields do (`onTextInput` = key / beforeinput / input with the new value,
// FormControlState as the dirty value, `onFocusChange` for focus / blur, Return = Enter + implicit
// submission). The page's own value changes (React's controlled inputs) come back through `sync`.
// `HYDRADOM_TEXT_EDIT=0` = no editor (old behaviour).

import UIKit
import SwiftUI

@MainActor
final class HydraTextEditor: NSObject, UITextFieldDelegate, UITextViewDelegate {
    static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_TEXT_EDIT"] != "0"

    var onTextInput: ((HNode, String?, String?, String?, String, String, NSRange?) -> Bool)?
    var onFocusChange: ((HNode, Bool) -> Void)?
    var onTextSelection: ((HNode, NSRange, String, Bool) -> Void)?

    /// Host points per CSS px (Desktop view mode's page scale when the field sits over the stationary
    /// Metal view; 1 otherwise): the field's font and insets follow the zoomed page.
    var zoom: CGFloat = 1
    private(set) var node: HNode?
    private(set) var isFixed = false
    private(set) var control: UIView?
    private var suppress = false
    private var applyingSelection = false
    private var selectionRevision: UInt64?

    /// A text control the keyboard can edit (`TextEntryControl.isTextEntryControl` minus editing hosts).
    static func canEdit(_ node: HNode) -> Bool {
        let tag = (node.tagName ?? "").lowercased()
        guard tag == "input" || tag == "textarea" else { return false }
        return TextEntryControl.isTextEntryControl(node)
    }

    /// Shows the editor for `node` at `borderBox` (host coordinates) and gives it the keyboard.
    func begin(_ node: HNode, style: ResolvedStyle?, borderBox: CGRect, fixed: Bool, background: UIColor, in host: UIView,
               above sibling: UIView? = nil) {
        if self.node == node, let control, control.isFirstResponder { place(borderBox: borderBox, style: style); return }
        end(notify: true)
        self.node = node
        typedValues.removeAll()
        isFixed = fixed
        let tag = (node.tagName ?? "").lowercased()
        let value = node.attributes["value"] ?? (tag == "textarea" ? node.textDescendants : "")
        let font = CoreTextMeasurer.resolvedFace(style ?? ResolvedStyle(), size: (style?.fontSize ?? 16) * zoom).font
        let color = style?.color.map { UIColor($0) } ?? .black
        let view: UIView
        if tag == "textarea" {
            let tv = UITextView()
            tv.textContainerInset = .zero
            tv.textContainer.lineFragmentPadding = 0
            tv.font = font
            tv.textColor = color
            tv.text = value
            tv.autocapitalizationType = .none
            tv.delegate = self
            view = tv
        } else {
            let tf = UITextField()
            tf.borderStyle = .none
            tf.font = font
            tf.textColor = color
            tf.text = value
            let type = (node.attributes["type"] ?? "text").lowercased()
            tf.isSecureTextEntry = type == "password"
            switch type {
            case "email": tf.keyboardType = .emailAddress
            case "number": tf.keyboardType = .decimalPad
            case "url": tf.keyboardType = .URL
            case "tel": tf.keyboardType = .phonePad
            case "search": tf.keyboardType = .webSearch
            default: tf.keyboardType = .default
            }
            switch (node.attributes["autocomplete"] ?? "").lowercased() {
            case "username": tf.textContentType = .username
            case "current-password": tf.textContentType = .password
            case "new-password": tf.textContentType = .newPassword
            case "email": tf.textContentType = .emailAddress
            default: if type == "password" { tf.textContentType = .password }
            }
            tf.autocapitalizationType = .none
            tf.autocorrectionType = type == "password" || type == "email" || type == "url" ? .no : .default
            tf.returnKeyType = .go
            if let placeholder = node.attributes["placeholder"], !placeholder.isEmpty {
                let pc = style?.placeholderColor.map { UIColor($0) } ?? FormControlTheme.placeholder
                tf.attributedPlaceholder = NSAttributedString(string: placeholder, attributes: [.foregroundColor: pc])
            }
            switch style?.textAlign {
            case .center: tf.textAlignment = .center
            case .right: tf.textAlignment = .right
            default: tf.textAlignment = .left
            }
            tf.delegate = self
            tf.addTarget(self, action: #selector(fieldChanged(_:)), for: .editingChanged)
            tf.addTarget(self, action: #selector(fieldReturn(_:)), for: .editingDidEndOnExit)
            view = tf
        }
        view.backgroundColor = background
        // Above the painted page: the Metal view sits at zPosition 1 000 001 inside the host view
        // (capture / non-stationary mode) or above the scroll view (`above`).
        view.layer.zPosition = 1_000_002
        if let sibling, sibling.superview === host { host.insertSubview(view, aboveSubview: sibling) } else { host.addSubview(view) }
        control = view
        place(borderBox: borderBox, style: style)
        selectionRevision = nil
        applyingSelection = true
        view.becomeFirstResponder()
        applyingSelection = false
        if onTextSelection != nil {
            sync()
            if selectionRevision == nil, view.isFirstResponder, let input = view as? any UITextInput {
                let editingValue = (view as? UITextField)?.text ?? (view as? UITextView)?.text ?? ""
                reportSelection(input, value: editingValue, initial: true)
            }
        }
        if KeyboardViewport.debug {
            print("[Keyboard] hydra editor begin <\(tag)> frame=\(view.frame) in=\(type(of: host)) above=\(sibling.map { String(describing: type(of: $0)) } ?? "-") window=\(view.window != nil) hidden=\(view.isHidden)")
        }
    }

    /// Content box of `borderBox` (border + padding in, at least one line tall).
    func place(borderBox: CGRect, style: ResolvedStyle?) {
        guard let control else { return }
        var r = borderBox
        if let st = style {
            let b = st.border, p = st.padding
            let insets = UIEdgeInsets(top: ((b.topWidth ?? b.width) + p.top) * zoom, left: ((b.leftWidth ?? b.width) + p.left) * zoom,
                                      bottom: ((b.bottomWidth ?? b.width) + p.bottom) * zoom, right: ((b.rightWidth ?? b.width) + p.right) * zoom)
            r = borderBox.inset(by: insets)
            if r.width < 4 || r.height < 4 { r = borderBox }
        }
        let font = (control as? UITextField)?.font ?? (control as? UITextView)?.font
        let line = font.map { ceil($0.lineHeight) } ?? 20
        if r.height < line && control is UITextField {
            r = CGRect(x: r.minX, y: r.midY - line / 2, width: r.width, height: line)
        }
        control.frame = r
    }

    /// Values this field reported while the user typed (newest last) and when the last one went out. The page runs on
    /// its own thread, so a controlled input writes back the value it saw a few keystrokes ago; showing that echo
    /// dropped the newer letters ("looks good" became "loos d" on a social site's comment box). WebKit fires `input`
    /// synchronously per keystroke, so its pages never lag. An echo of an older typed value within 2 s of a keystroke
    /// is not shown; anything else the page sets is.
    private var typedValues: [String] = []
    private var lastTypedAt: CFAbsoluteTime = 0

    private func noteTyped(_ value: String) {
        typedValues.append(value)
        if typedValues.count > 64 { typedValues.removeFirst(typedValues.count - 64) }
        lastTypedAt = CFAbsoluteTimeGetCurrent()
    }

    private func sameEditorValue(_ first: String, _ second: String) -> Bool {
        onTextSelection == nil ? first == second : first.utf16.elementsEqual(second.utf16)
    }

    private func isStaleEcho(_ value: String) -> Bool {
        guard let latest = typedValues.last, !sameEditorValue(value, latest),
              CFAbsoluteTimeGetCurrent() - lastTypedAt < 2 else { return false }
        return typedValues.dropLast().contains { sameEditorValue($0, value) }
    }

    /// A canceled edit intentionally restores an older value.
    func restoreRejectedEdit(for node: HNode) {
        guard self.node == node else { return }
        typedValues.removeAll(keepingCapacity: true)
        sync()
    }

    /// The page changed the control's value (a controlled input): show it, keep the caret.
    func sync() {
        guard let node, let control else { return }
        let tag = (node.tagName ?? "").lowercased()
        let value = node.attributes["value"] ?? (tag == "textarea" ? node.textDescendants : "")
        if isStaleEcho(value) { return }
        applyingSelection = true
        defer { applyingSelection = false }
        if let tf = control as? UITextField, tf.markedTextRange == nil,
           !sameEditorValue(tf.text ?? "", value) {
            let caret = tf.selectedTextRange.map { tf.offset(from: tf.beginningOfDocument, to: $0.start) }
            tf.text = value
            if let caret, let pos = tf.position(from: tf.beginningOfDocument, offset: min(caret, value.utf16.count)) {
                tf.selectedTextRange = tf.textRange(from: pos, to: pos)
            }
        } else if let tv = control as? UITextView, tv.markedTextRange == nil,
                  !sameEditorValue(tv.text ?? "", value) {
            let sel = tv.selectedRange
            tv.text = value
            tv.selectedRange = NSRange(location: min(sel.location, (value as NSString).length), length: 0)
        }
        if let input = control as? any UITextInput {
            applyStoredSelection(of: node, to: input, value: value)
        }
    }

    func syncFocusedTextSelection(for node: HNode, revision: UInt64) {
        guard self.node == node, let control, control.isFirstResponder, let input = control as? any UITextInput else { return }
        let value = (control as? UITextField)?.text ?? (control as? UITextView)?.text ?? ""
        applyingSelection = true
        defer { applyingSelection = false }
        applyStoredSelection(of: node, to: input, value: value, revision: revision)
    }

    private func applyStoredSelection(of node: HNode, to input: any UITextInput, value: String, revision: UInt64? = nil) {
        guard onTextSelection != nil, input.markedTextRange == nil,
              let update = FormControlState.shared.textSelection(of: node, value: value, revision: revision),
              selectionRevision != update.revision else { return }
        selectionRevision = update.revision
        TextControlEditorSelection.apply(update.offsets, to: input)
    }

    private func reportSelection(_ input: any UITextInput, value: String, initial: Bool = false) {
        guard let onTextSelection, !applyingSelection, !suppress, let node, input.markedTextRange == nil,
              let bounds = TextControlEditorSelection.read(input) else { return }
        onTextSelection(node, bounds, value, initial)
    }

    /// Removes the editor; `notify` = the page gets its blur (a native resign) — not when the
    /// page itself blurred or removed the control.
    func end(notify: Bool) {
        guard let control else { node = nil; return }
        let n = node
        self.control = nil
        node = nil
        suppress = !notify
        if control.isFirstResponder { control.resignFirstResponder() }
        suppress = false
        control.removeFromSuperview()
        if KeyboardViewport.debug, let n { print("[Keyboard] hydra editor end <\(n.tagName ?? "?")> notify=\(notify)") }
    }

    var isEditing: Bool { control?.isFirstResponder == true }
    /// The view the field lives in (to convert rects into, and to keep it above a GPU view).
    var container: UIView? { control?.superview }
    /// Hidden while its control is scrolled out of the page's visible area.
    func setVisible(_ visible: Bool) { control?.isHidden = !visible }

    // MARK: UITextField

    func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
        guard let node, let onTextInput else { return true }
        let current = textField.text ?? ""
        let newValue = (current as NSString).replacingCharacters(in: range, with: string)
        let d = RenderRules.editingEventData(replacement: string, deletedLength: range.length)
        return onTextInput(node, d.key, d.code, d.data, d.inputType, newValue,
                           TextControlEditorSelection.insertion(after: range, replacement: string))
    }

    @objc private func fieldChanged(_ textField: UITextField) {
        guard let node else { return }
        noteTyped(textField.text ?? "")
        FormControlState.shared.setState(node, "value", textField.text ?? "")
        FormControlState.shared.setDirty(node, "value", true)
    }

    @objc private func fieldReturn(_ textField: UITextField) {
        guard let node else { return }
        _ = onTextInput?(node, "Enter", "Enter", nil, "insertLineBreak", textField.text ?? "", nil)
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
        if !suppress, let node { onFocusChange?(node, true) }
    }

    func textFieldDidChangeSelection(_ textField: UITextField) {
        guard control === textField, textField.isFirstResponder else { return }
        reportSelection(textField, value: textField.text ?? "")
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        endedEditing(textField)
    }

    // MARK: UITextView

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        guard let node, let onTextInput else { return true }
        let newValue = (textView.text as NSString).replacingCharacters(in: range, with: text)
        let d = RenderRules.editingEventData(replacement: text, deletedLength: range.length)
        // A Return in a textarea inserts a line break (no implicit submission).
        let inputType = d.inputType == "insertLineBreak" ? "insertLineBreak" : d.inputType
        let allowed = onTextInput(node, d.key, d.code, d.data, inputType, newValue,
                                  TextControlEditorSelection.insertion(after: range, replacement: text))
        // Return: the page decides (a canceled keydown — search boxes — inserts nothing); the
        // field shows the value the page ends up with (`sync`).
        return allowed && !(text == "\n" || text == "\r\n")
    }

    func textViewDidChange(_ textView: UITextView) {
        guard let node else { return }
        noteTyped(textView.text)
        FormControlState.shared.setState(node, "value", textView.text)
        FormControlState.shared.setDirty(node, "value", true)
    }

    func textViewDidBeginEditing(_ textView: UITextView) {
        if !suppress, let node { onFocusChange?(node, true) }
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        guard control === textView, textView.isFirstResponder else { return }
        reportSelection(textView, value: textView.text ?? "")
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        endedEditing(textView)
    }

    /// The user dismissed the keyboard (or another field took it): blur, and drop the editor so the
    /// painted control shows again.
    private func endedEditing(_ view: UIView) {
        guard view === control, let node else { return }
        if !suppress { onFocusChange?(node, false) }
        control = nil
        self.node = nil
        view.removeFromSuperview()
    }
}

/// UIKit and JavaScript both express text offsets in UTF-16. UIKit does not expose which
/// endpoint anchors a selection, so the DOM stores the scripted direction separately.
@MainActor
enum TextControlEditorSelection {
    static func insertion(after range: NSRange, replacement: String) -> NSRange {
        NSRange(location: range.location + replacement.utf16.count, length: 0)
    }

    static func read(_ input: any UITextInput) -> NSRange? {
        guard let range = input.selectedTextRange else { return nil }
        let start = input.offset(from: input.beginningOfDocument, to: range.start)
        let end = input.offset(from: input.beginningOfDocument, to: range.end)
        guard start >= 0, end >= start else { return nil }
        return NSRange(location: start, length: end - start)
    }

    static func apply(_ range: NSRange, to input: any UITextInput) {
        guard read(input) != range,
              let start = input.position(from: input.beginningOfDocument, offset: range.location),
              let end = input.position(from: input.beginningOfDocument, offset: NSMaxRange(range)) else { return }
        input.selectedTextRange = input.textRange(from: start, to: end)
    }
}
