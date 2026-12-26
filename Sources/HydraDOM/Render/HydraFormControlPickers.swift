#if canImport(UIKit) && !os(watchOS)
import UIKit
import PhotosUI
import UniformTypeIdentifiers
import Just

// MARK: - Native pickers for date / time / color / file inputs on stream pages
//
// Mobile Safari answers a tap on these controls (after the page's click, unless it was canceled) with a native picker:
//  * date, time, datetime-local, month, week: a `UIDatePicker` (inline calendar for dates, wheels for time,
//    year-and-month for month) in a sheet with Reset and Done; `min` / `max` bound it;
//  * color: `UIColorPickerViewController` (no alpha), seeded with the value;
//  * file: a menu of Photo Library (`PHPickerViewController`) and Choose File (`UIDocumentPickerViewController`),
//    `multiple` allowing several; the chosen files become the input's `files` (File objects in a FileList, value
//    "C:\fakepath\<name>") and the paint shows their names (HydraFormControlsParity). Each committed value goes through
//    the host's text-input path with no key (`JustPageInput.edit`), which sets the value and fires `input` then
//    `change` — what Safari fires when a picker changes the value. the browser app's UIKit renderer had no pickers for
//    these types (it drew them as text fields with the keyboard). `HYDRADOM_FORM_PICKERS_LEGACY=1` = no picker (as before).
//    `HYDRADOM_FORM_CONTROLS_DEBUG=1` logs `[FormControls]` lines.
@MainActor
enum HydraFormControlPickers {
    nonisolated static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_FORM_PICKERS_LEGACY"] == "1"
    static let dateTypes: Set<String> = ["date", "time", "month", "week", "datetime-local"]

    /// The picker kind for a tapped node, nil when it opens none.
    static func kind(of node: HNode) -> String? {
        guard !legacy, node.tagName == "input" else { return nil }
        if node.attributes["disabled"] != nil || node.attributes["readonly"] != nil { return nil }
        let type = (node.attributes["type"] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        if dateTypes.contains(type) || type == "color" || type == "file" { return type }
        return nil
    }

    /// Called on main after the page ran the click (`allowed` = not canceled). Returns true when a picker opened.
    @discardableResult
    static func present(for node: HNode, host: HydraStreamHost?, view: UIView?) -> Bool {
        guard let type = kind(of: node), let host, let presenter = topController(from: view) else { return false }
        HydraFormControlsParity.log("picker for <input type=\(type)>")
        switch type {
        case "color": presentColor(node, host: host, from: presenter)
        case "file": presentFileMenu(node, host: host, from: presenter, view: view)
        default: presentDate(node, type: type, host: host, from: presenter)
        }
        return true
    }

    private static func topController(from view: UIView?) -> UIViewController? {
        var vc = view?.window?.rootViewController
        while let p = vc?.presentedViewController, !p.isBeingDismissed { vc = p }
        return vc
    }

    fileprivate static func commit(_ node: HNode, value: String, host: HydraStreamHost) {
        HydraFormControlsParity.log("commit '\(value)'")
        _ = host.handleRendererTextInput(node: node, key: nil, code: nil, data: nil, inputType: nil,
                                         value: value, selectionAfterEdit: nil)
    }

    // MARK: date / time

    private static let posix = Locale(identifier: "en_US_POSIX")
    private static let utc = TimeZone(secondsFromGMT: 0)!

    private static func isoFormatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = posix
        f.timeZone = utc
        f.dateFormat = format
        return f
    }

    static func parse(_ value: String?, type: String) -> Date? {
        guard let v = value?.trimmingCharacters(in: .whitespaces), !v.isEmpty else { return nil }
        switch type {
        case "date": return isoFormatter("yyyy-MM-dd").date(from: v)
        case "time": return isoFormatter(v.count > 5 ? "HH:mm:ss" : "HH:mm").date(from: String(v.prefix(8)))
        case "month": return isoFormatter("yyyy-MM").date(from: v)
        case "datetime-local":
            let t = v.replacingOccurrences(of: " ", with: "T")
            return isoFormatter(t.count > 16 ? "yyyy-MM-dd'T'HH:mm:ss" : "yyyy-MM-dd'T'HH:mm").date(from: String(t.prefix(19)))
        case "week":
            let parts = v.uppercased().split(separator: "-")
            guard parts.count == 2, let y = Int(parts[0]), parts[1].hasPrefix("W"), let w = Int(parts[1].dropFirst()) else { return nil }
            var cal = Calendar(identifier: .iso8601); cal.timeZone = utc
            return cal.date(from: DateComponents(weekday: 2, weekOfYear: w, yearForWeekOfYear: y))
        default: return nil
        }
    }

    static func serialize(_ d: Date, type: String) -> String {
        switch type {
        case "date": return isoFormatter("yyyy-MM-dd").string(from: d)
        case "time": return isoFormatter("HH:mm").string(from: d)
        case "month": return isoFormatter("yyyy-MM").string(from: d)
        case "datetime-local": return isoFormatter("yyyy-MM-dd'T'HH:mm").string(from: d)
        case "week":
            var cal = Calendar(identifier: .iso8601); cal.timeZone = utc
            let c = cal.dateComponents([.weekOfYear, .yearForWeekOfYear], from: d)
            return String(format: "%04d-W%02d", c.yearForWeekOfYear ?? 1970, c.weekOfYear ?? 1)
        default: return ""
        }
    }

    private static func presentDate(_ node: HNode, type: String, host: HydraStreamHost, from presenter: UIViewController) {
        let vc = HydraDatePickerController(node: node, type: type, host: host)
        if let sheet = vc.sheetPresentationController {
            sheet.detents = type == "time" || type == "month" ? [.medium()] : [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        presenter.present(vc, animated: true)
    }

    // MARK: color

    private static func presentColor(_ node: HNode, host: HydraStreamHost, from presenter: UIViewController) {
        let picker = UIColorPickerViewController()
        picker.supportsAlpha = false
        picker.selectedColor = UIColor(cgColor: HydraFormControlsParity.colorValue(node))
        let delegate = HydraColorPickerDelegate(node: node, host: host)
        objc_setAssociatedObject(picker, &HydraColorPickerDelegate.key, delegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        picker.delegate = delegate
        presenter.present(picker, animated: true)
    }

    static func hex(_ c: UIColor) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        let srgb = c.cgColor.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)
        if let comps = srgb?.components, comps.count >= 3 { r = comps[0]; g = comps[1]; b = comps[2] } else { c.getRed(&r, green: &g, blue: &b, alpha: &a) }
        func byte(_ v: CGFloat) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02x%02x%02x", byte(r), byte(g), byte(b))
    }

    // MARK: file

    private static func presentFileMenu(_ node: HNode, host: HydraStreamHost, from presenter: UIViewController, view: UIView?) {
        let multiple = node.attributes["multiple"] != nil
        let accept = (node.attributes["accept"] ?? "").lowercased()
        let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        let delegate = HydraFilePickerDelegate(node: node, host: host)
        let wantsMedia = accept.isEmpty || accept.contains("image") || accept.contains("video")
        if wantsMedia {
            sheet.addAction(UIAlertAction(title: "Photo Library", style: .default) { _ in
                var cfg = PHPickerConfiguration()
                cfg.selectionLimit = multiple ? 0 : 1
                if accept.contains("image") && !accept.contains("video") { cfg.filter = .images }
                else if accept.contains("video") && !accept.contains("image") { cfg.filter = .videos }
                let picker = PHPickerViewController(configuration: cfg)
                objc_setAssociatedObject(picker, &HydraFilePickerDelegate.key, delegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                picker.delegate = delegate
                presenter.present(picker, animated: true)
            })
        }
        sheet.addAction(UIAlertAction(title: "Choose File", style: .default) { _ in
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes(accept), asCopy: true)
            picker.allowsMultipleSelection = multiple
            objc_setAssociatedObject(picker, &HydraFilePickerDelegate.key, delegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            picker.delegate = delegate
            presenter.present(picker, animated: true)
        })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
            // Safari fires `cancel` at the input when the chooser is dismissed without a choice.
            host.fireCancel(node)
        })
        if let pop = sheet.popoverPresentationController {
            pop.sourceView = view ?? presenter.view
            // Anchored at the control, as Safari's menu (the view's centre when the box is unknown).
            if let view = view as? HydraRenderView, let box = view.controlBox(for: node), view.bounds.intersects(box) {
                pop.sourceRect = box
            } else {
                pop.sourceRect = CGRect(x: (pop.sourceView?.bounds.midX ?? 0), y: (pop.sourceView?.bounds.midY ?? 0), width: 1, height: 1)
            }
        }
        presenter.present(sheet, animated: true)
    }

    private static func contentTypes(_ accept: String) -> [UTType] {
        var out: [UTType] = []
        for raw in accept.split(separator: ",") {
            let t = raw.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            if t.hasPrefix(".") { if let u = UTType(filenameExtension: String(t.dropFirst())) { out.append(u) }; continue }
            if t == "image/*" { out.append(.image); continue }
            if t == "video/*" { out.append(.movie); continue }
            if t == "audio/*" { out.append(.audio); continue }
            if let u = UTType(mimeType: t) { out.append(u) }
        }
        return out.isEmpty ? [.item] : out
    }

    struct PickedFile { var name: String; var type: String; var data: Data; var lastModified: Double }

    /// Files over this size are not handed to the page (they cross as base64 text).
    static let maxFileBytes = 64 << 20

    static func deliver(_ files: [PickedFile], to node: HNode, host: HydraStreamHost) {
        HydraFormControlsParity.setChosenFiles(files.map(\.name), for: node)
        HydraFormControlsParity.log("files: \(files.map { "\($0.name) \($0.data.count) B" })")
        host.deliverFiles(files, to: node)
    }
}

// MARK: - Controllers / delegates

@MainActor
private final class HydraDatePickerController: UIViewController {
    let node: HNode
    let type: String
    weak var host: HydraStreamHost?
    let picker = UIDatePicker()

    init(node: HNode, type: String, host: HydraStreamHost) {
        self.node = node; self.type = type; self.host = host
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .pageSheet
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        picker.timeZone = TimeZone(secondsFromGMT: 0)
        switch type {
        case "time": picker.datePickerMode = .time; picker.preferredDatePickerStyle = .wheels
        case "datetime-local": picker.datePickerMode = .dateAndTime; picker.preferredDatePickerStyle = .inline
        case "month": picker.datePickerMode = .yearAndMonth; picker.preferredDatePickerStyle = .wheels
        default: picker.datePickerMode = .date; picker.preferredDatePickerStyle = .inline
        }
        if let d = HydraFormControlPickers.parse(node.attributes["value"], type: type) { picker.date = d }
        picker.minimumDate = HydraFormControlPickers.parse(node.attributes["min"], type: type)
        picker.maximumDate = HydraFormControlPickers.parse(node.attributes["max"], type: type)
        picker.addTarget(self, action: #selector(changed), for: .valueChanged)
        let bar = UIToolbar()
        bar.items = [UIBarButtonItem(title: "Reset", style: .plain, target: self, action: #selector(reset)),
                     UIBarButtonItem(systemItem: .flexibleSpace),
                     UIBarButtonItem(title: "Done", style: .done, target: self, action: #selector(done))]
        let stack = UIStackView(arrangedSubviews: [bar, picker])
        stack.axis = .vertical
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -8),
        ])
    }

    private func send(_ value: String) {
        guard let host, value != (node.attributes["value"] ?? "") else { return }
        HydraFormControlPickers.commit(node, value: value, host: host)
    }
    @objc private func changed() { send(HydraFormControlPickers.serialize(picker.date, type: type)) }
    @objc private func reset() { send(""); dismiss(animated: true) }
    @objc private func done() {
        // Done with an untouched empty field picks the shown date, as Safari does.
        send(HydraFormControlPickers.serialize(picker.date, type: type))
        dismiss(animated: true)
    }
}

@MainActor
private final class HydraColorPickerDelegate: NSObject, UIColorPickerViewControllerDelegate {
    nonisolated(unsafe) static var key: UInt8 = 0
    let node: HNode
    weak var host: HydraStreamHost?
    init(node: HNode, host: HydraStreamHost) { self.node = node; self.host = host }

    func colorPickerViewController(_ viewController: UIColorPickerViewController, didSelect color: UIColor, continuously: Bool) {
        guard let host else { return }
        let v = HydraFormControlPickers.hex(color)
        if v != (node.attributes["value"] ?? "#000000").lowercased() { HydraFormControlPickers.commit(node, value: v, host: host) }
    }
}

@MainActor
private final class HydraFilePickerDelegate: NSObject, PHPickerViewControllerDelegate, UIDocumentPickerDelegate {
    nonisolated(unsafe) static var key: UInt8 = 0
    let node: HNode
    weak var host: HydraStreamHost?
    init(node: HNode, host: HydraStreamHost) { self.node = node; self.host = host }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let host else { return }
        if results.isEmpty { host.fireCancel(node); return }
        let node = self.node
        var files = [HydraFormControlPickers.PickedFile?](repeating: nil, count: results.count)
        let group = DispatchGroup()
        for (i, r) in results.enumerated() {
            let provider = r.itemProvider
            guard let typeID = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .image) == true || UTType($0)?.conforms(to: .movie) == true })
                ?? provider.registeredTypeIdentifiers.first else { continue }
            group.enter()
            provider.loadFileRepresentation(forTypeIdentifier: typeID) { url, _ in
                defer { group.leave() }
                guard let url, let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                      data.count <= HydraFormControlPickers.maxFileBytes else { return }
                let ut = UTType(typeID)
                let name = url.lastPathComponent
                let f = HydraFormControlPickers.PickedFile(name: name, type: ut?.preferredMIMEType ?? "application/octet-stream",
                                                           data: data, lastModified: Date().timeIntervalSince1970 * 1000)
                DispatchQueue.main.async { files[i] = f }
            }
        }
        group.notify(queue: .main) {
            HydraFormControlPickers.deliver(files.compactMap { $0 }, to: node, host: host)
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let host else { return }
        var files: [HydraFormControlPickers.PickedFile] = []
        for url in urls {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count <= HydraFormControlPickers.maxFileBytes else { continue }
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let modified = (attrs?[.modificationDate] as? Date) ?? Date()
            files.append(.init(name: url.lastPathComponent,
                               type: UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "",
                               data: data, lastModified: modified.timeIntervalSince1970 * 1000))
        }
        HydraFormControlPickers.deliver(files, to: node, host: host)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { host?.fireCancel(node) }
}

// MARK: - Page side

extension HydraStreamHost {
    /// `cancel` at a file input whose chooser closed without a choice (HTML: fire `cancel`, bubbles).
    func fireCancel(_ node: HNode) {
        guard let page, page.scriptsRunning else { return }
        nonisolated(unsafe) let n = node
        page.core.onPage { script in
            _ = script.dispatch(JustHostEvent(.event, "cancel", bubbles: true), at: n)
            script.finishHostTask()
        }
    }

    /// The chosen files become the input's FileList (File objects), then `input` + `change` fire.
    func deliverFiles(_ files: [HydraFormControlPickers.PickedFile], to node: HNode) {
        guard let page, page.scriptsRunning else { return }
        let payload: [[Any]] = files.map { [$0.name, $0.type, $0.data.base64EncodedString(), $0.lastModified] }
        guard let json = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: json, encoding: .utf8) else { return }
        nonisolated(unsafe) let n = node
        page.core.onPage { script in
            guard let ctx = script.context else { return }
            let source = """
            (function (input, json) {
              var specs = JSON.parse(json), files = [];
              for (var i = 0; i < specs.length; i++) {
                var s = specs[i], bin = atob(s[2]), bytes = new Uint8Array(bin.length);
                for (var j = 0; j < bin.length; j++) bytes[j] = bin.charCodeAt(j);
                files.push(new File([bytes], s[0], { type: s[1], lastModified: s[3] }));
              }
              var dt = new DataTransfer();
              for (var k = 0; k < files.length; k++) dt.items.add(files[k]);
              var list = dt.files;
              try { input.files = list; } catch (e) {}
              if (input.files !== list) Object.defineProperty(input, 'files', { configurable: true, get: function () { return list; } });
              var shown = files.length ? 'C:\\\\fakepath\\\\' + files[0].name : '';
              var proto = Object.getPrototypeOf(input), d = null;
              while (proto && !(d = Object.getOwnPropertyDescriptor(proto, 'value'))) proto = Object.getPrototypeOf(proto);
              Object.defineProperty(input, 'value', { configurable: true,
                get: function () { return shown; },
                set: function (v) { if (String(v) === '') { shown = ''; list = new DataTransfer().files; } else if (d && d.set) d.set.call(input, v); } });
              return files.length;
            })
            """
            let f = ctx.eval(source: source, filename: "hydra-file-picker")
            if f.isException { ctx.release(ctx.takeException()); return }
            let input = ctx.wrap(n.host)
            let arg = ctx.string(text)
            let r = ctx.call(f, this: .undefined, args: [input, arg])
            if r.isException {
                let e = ctx.takeException()
                HydraFormControlsParity.log("file delivery threw: \(ctx.errorText(e) ?? "?")")
                ctx.release(e)
            } else {
                ctx.release(r)
            }
            ctx.release(arg); ctx.release(input); ctx.release(f)
            script.input.edit(n, key: nil, code: nil, data: nil, inputType: nil, value: nil)
        }
    }
}
#endif
