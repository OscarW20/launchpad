#if os(macOS)
import Foundation
import WebKit
import LaunchpadCore

/// The newer things a bot can do in the built-in browser. `WebPaneService` has already checked the arguments and that the tab is the
/// bot's own; this runs them in the web view.
extension WebPaneCenter {
    private static let press = #"""
    const parts = key.split('+'); const k = parts.pop(); const mods = parts.map(p => p.toLowerCase());
    const el = document.activeElement || document.body;
    const codes = { Enter: 13, Tab: 9, Escape: 27, Backspace: 8, Delete: 46, ArrowUp: 38, ArrowDown: 40, ArrowLeft: 37, ArrowRight: 39, Space: 32, Home: 36, End: 35, PageUp: 33, PageDown: 34 };
    const ch = k === 'Space' ? ' ' : k;
    const code = codes[k] || (k.length === 1 ? k.toUpperCase().charCodeAt(0) : 0);
    const init = { key: ch, code: k.length === 1 ? 'Key' + k.toUpperCase() : k, keyCode: code, which: code, bubbles: true, cancelable: true,
      ctrlKey: mods.includes('control') || mods.includes('ctrl'), shiftKey: mods.includes('shift'), altKey: mods.includes('alt') || mods.includes('option'),
      metaKey: mods.includes('meta') || mods.includes('command') || mods.includes('cmd') };
    const go = el.dispatchEvent(new KeyboardEvent('keydown', init));
    const plain = !init.ctrlKey && !init.metaKey && !init.altKey;
    if (go && plain) {
      if (k === 'Enter') {
        if (el.form && el.tagName !== 'TEXTAREA') { el.form.requestSubmit ? el.form.requestSubmit() : el.form.submit(); }
        else if (el.tagName === 'BUTTON' || el.tagName === 'A' || el.getAttribute('role') === 'button') el.click();
      } else if (k === 'Space' && (el.tagName === 'BUTTON' || (el.tagName === 'INPUT' && /^(checkbox|radio|button|submit)$/.test(el.type)))) el.click();
      else if (k === 'Tab') {
        const all = Array.from(document.querySelectorAll('a[href],button,input:not([type=hidden]),select,textarea,[tabindex]:not([tabindex="-1"])')).filter(e => !e.disabled && e.offsetParent !== null);
        const i = all.indexOf(el), next = all[(i + (init.shiftKey ? -1 : 1) + all.length) % all.length]; if (next) next.focus();
      } else if (ch.length === 1 && 'value' in el && !el.readOnly) {
        const proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
        Object.getOwnPropertyDescriptor(proto, 'value').set.call(el, String(el.value) + ch);
        el.dispatchEvent(new InputEvent('input', { bubbles: true, data: ch, inputType: 'insertText' }));
      } else if (k === 'Backspace' && 'value' in el && !el.readOnly) {
        const proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
        Object.getOwnPropertyDescriptor(proto, 'value').set.call(el, String(el.value).slice(0, -1));
        el.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'deleteContentBackward' }));
      }
    }
    el.dispatchEvent(new KeyboardEvent('keyup', init));
    return 'Pressed ' + key + '.';
    """#

    private static let scroll = #"""
    if (ref) {
      const el = window.__lpRefs && window.__lpRefs.get(ref);
      if (!el || !el.isConnected) return 'ERR stale: that ref is gone (the page changed). Read the page again.';
      el.scrollIntoView({ block: 'center' });
    } else {
      const amt = amount > 0 ? amount : Math.round(window.innerHeight * 0.8);
      if (direction === 'top') window.scrollTo(0, 0);
      else if (direction === 'bottom') window.scrollTo(0, document.documentElement.scrollHeight);
      else if (direction === 'up') window.scrollBy(0, -amt);
      else window.scrollBy(0, amt);
    }
    return 'Scrolled. Position ' + Math.round(window.scrollY) + ' of ' + Math.max(0, Math.round(document.documentElement.scrollHeight - window.innerHeight)) + '.';
    """#

    private static let hover = #"""
    const el = window.__lpRefs && window.__lpRefs.get(ref);
    if (!el || !el.isConnected) return 'ERR stale: that ref is gone (the page changed). Read the page again.';
    el.scrollIntoView({ block: 'center' });
    const r = el.getBoundingClientRect(), o = { bubbles: true, cancelable: true, clientX: r.left + r.width / 2, clientY: r.top + r.height / 2 };
    for (const t of ['pointerover', 'pointerenter', 'mouseover', 'mouseenter', 'pointermove', 'mousemove']) el.dispatchEvent(new MouseEvent(t, o));
    return 'Hovered ' + ref + '.';
    """#

    private static let present = #"""
    return (!!selector && !!document.querySelector(selector)) || (!!text && !!document.body && document.body.innerText.includes(text));
    """#

    private static let upload = #"""
    const el = window.__lpRefs && window.__lpRefs.get(ref);
    if (!el || !el.isConnected) return 'ERR stale: that ref is gone (the page changed). Read the page again.';
    let input = (el.tagName === 'INPUT' && el.type === 'file') ? el : null;
    if (!input && el.tagName === 'LABEL' && el.control) input = el.control;
    if (!input) input = el.querySelector && el.querySelector('input[type=file]');
    if (!input) input = (el.closest && el.closest('form') || document).querySelector('input[type=file]');
    if (!input) return 'ERR no-file-input: no file box found there.';
    const bin = atob(b64), bytes = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
    const dt = new DataTransfer(); dt.items.add(new File([bytes], name, { type: mime }));
    input.files = dt.files;
    input.dispatchEvent(new Event('input', { bubbles: true })); input.dispatchEvent(new Event('change', { bubbles: true }));
    return 'Attached ' + name + ' (' + bytes.length + ' bytes) to the file box.';
    """#

    func perform(tab id: String, action: String, opts: [String: String], owner: BrowserOwner) async throws -> WebPaneResponse {
        guard let t = tab(id) else { throw WebPaneError.gone }
        func num(_ k: String, _ fallback: Int) -> Int { opts[k].flatMap { Int($0) } ?? fallback }
        func ok(_ s: String) -> WebPaneResponse { .init(ok: !s.hasPrefix("ERR"), text: s) }

        if action == "dialog" {
            let accept = (opts["kind"] ?? "").lowercased() == "accept"
            guard let d = t.dialog else { return .init(ok: false, text: "There's no dialog open on that page.") }
            t.resolveDialog(accept: accept, text: opts["text"])
            try? await Task.sleep(nanoseconds: 200_000_000)
            return .init(ok: true, text: "\(accept ? "Accepted" : "Dismissed") the \(d.kind) box.")
        }
        if let d = t.dialog { throw WebPaneError.dialog("\(d.kind) box: \"\(d.message)\"") }

        switch action {
        case "read":
            let text = try await run(WebPaneScripts.read, in: id, arguments: ["selector": opts["selector"] ?? "", "maxRefs": WebPaneScripts.effectiveMaxRefs(num("max_refs", -1))])
            return ok(text)
        case "evaluate":
            let source = opts["script"] ?? ""
            let body = source.contains("return") ? source : "return (\n\(source)\n);"
            let value: Any?
            do { value = try await t.webView.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page) }
            catch { return .init(ok: false, text: "ERR js: \(error.localizedDescription)") }
            var text: String
            switch value {
            case nil, is NSNull: text = "undefined"
            case let s as String: text = s
            case let v?:
                if JSONSerialization.isValidJSONObject(v), let d = try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys]) { text = String(decoding: d, as: UTF8.self) }
                else { text = String(describing: v) }
            }
            if text.count > 20_000 { text = String(text.prefix(20_000)) + "\n… (result cut at 20000 characters)" }
            return .init(ok: true, text: text)
        case "press":
            return ok(try await run(Self.press, in: id, arguments: ["key": opts["key"] ?? ""]))
        case "scroll":
            return ok(try await run(Self.scroll, in: id, arguments: ["ref": opts["ref"] ?? "", "direction": (opts["direction"] ?? "down").lowercased(), "amount": num("amount", 0)]))
        case "hover":
            return ok(try await run(Self.hover, in: id, arguments: ["ref": opts["ref"] ?? ""]))
        case "select":
            return ok(try await run(WebPaneScripts.type, in: id, arguments: ["ref": opts["ref"] ?? "", "text": opts["text"] ?? "", "submit": false]))
        case "back", "forward", "reload":
            if action == "back" { guard t.webView.canGoBack else { return .init(ok: false, text: "ERR history: there's no earlier page.") }; t.webView.goBack() }
            else if action == "forward" { guard t.webView.canGoForward else { return .init(ok: false, text: "ERR history: there's no later page.") }; t.webView.goForward() }
            else { t.webView.reload() }
            await t.settle()
            return .init(ok: true, text: "Done. Now at \(t.url). Read the page to see it.")
        case "wait":
            let seconds = min(60, max(1, num("timeout", 10)))
            let deadline = Date().addingTimeInterval(Double(seconds))
            let args: [String: Any] = ["selector": opts["selector"] ?? "", "text": opts["text"] ?? ""]
            while Date() < deadline {
                if let d = t.dialog { throw WebPaneError.dialog("\(d.kind) box: \"\(d.message)\"") }
                let found = try? await t.webView.callAsyncJavaScript(Self.present, arguments: args, in: nil, contentWorld: .page)
                if (found as? Bool) == true { return .init(ok: true, text: "Found it.") }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            return .init(ok: false, text: "ERR timeout: not there after \(seconds)s.")
        case "upload":
            let url = URL(fileURLWithPath: ((opts["path"] ?? "") as NSString).expandingTildeInPath).resolvingSymlinksInPath()
            // Unrestricted drops the 25 MB cap; 1 GB stays as a sanity limit because the file travels through the page as text.
            let limit = WebPaneAccess.unrestricted ? 1 << 30 : 25 << 20
            guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int, size <= limit else {
                return .init(ok: false, text: "ERR size: files over \(WebPaneAccess.unrestricted ? "1 GB" : "25 MB") can't be uploaded this way.")
            }
            guard let data = try? Data(contentsOf: url) else { return .init(ok: false, text: "ERR read: couldn't read that file.") }
            return ok(try await run(Self.upload, in: id, arguments: ["ref": opts["ref"] ?? "", "b64": data.base64EncodedString(), "name": url.lastPathComponent, "mime": mimeType(for: url)]))
        case "download":
            let seconds = min(60, max(1, num("timeout", 30)))
            t.downloadDir = paths?.workspace(owner.botId).appendingPathComponent("downloads", isDirectory: true)
            if let raw = opts["url"], !raw.isEmpty, let source = URL(string: raw) {
                return await fetch(source, into: t, seconds: seconds)
            }
            let before = t.downloaded.count
            t.clearDownloadFailure()
            let clicked = try await run(WebPaneScripts.click, in: id, arguments: ["ref": opts["ref"] ?? ""])
            if clicked.hasPrefix("ERR") { return .init(ok: false, text: clicked) }
            let deadline = Date().addingTimeInterval(Double(seconds))
            while Date() < deadline {
                if t.downloaded.count > before, let file = t.downloaded.last { return .init(ok: true, text: "Saved \(file.path)") }
                if let failure = t.downloadFailure { return .init(ok: false, text: "ERR download: \(failure)") }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            return .init(ok: false, text: "ERR timeout: no download started. The page may have opened it instead; try `download` with the file's url.")
        default:
            return .init(ok: false, text: "Unknown action.")
        }
    }

    /// Downloads a file by address using the tab's own sign-in, so a file behind a login works.
    private func fetch(_ source: URL, into t: WebTab, seconds: Int) async -> WebPaneResponse {
        let stored = await t.webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        var request = URLRequest(url: source)
        request.timeoutInterval = Double(seconds)
        let relevant = stored.filter { c in
            guard let host = source.host else { return false }
            let d = c.domain.hasPrefix(".") ? String(c.domain.dropFirst()) : c.domain
            return host == d || host.hasSuffix("." + d)
        }
        for (k, v) in HTTPCookie.requestHeaderFields(with: relevant) { request.setValue(v, forHTTPHeaderField: k) }
        let agent = try? await t.webView.callAsyncJavaScript("return navigator.userAgent", arguments: [:], in: nil, contentWorld: .page) as? String
        if let agent { request.setValue(agent, forHTTPHeaderField: "User-Agent") }
        let temp: URL, response: URLResponse
        do { (temp, response) = try await URLSession.shared.download(for: request) }
        catch { return .init(ok: false, text: "ERR download: \(error.localizedDescription)") }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return .init(ok: false, text: "ERR download: the site answered \(http.statusCode).") }
        let dir = t.downloadDir ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var name = response.suggestedFilename ?? source.lastPathComponent
        if name.isEmpty || name == "/" { name = "download" }
        name = (name as NSString).lastPathComponent
        var target = dir.appendingPathComponent(name)
        var n = 1
        while FileManager.default.fileExists(atPath: target.path) {
            target = dir.appendingPathComponent("\((name as NSString).deletingPathExtension) \(n)").appendingPathExtension((name as NSString).pathExtension)
            n += 1
        }
        do { try FileManager.default.moveItem(at: temp, to: target) } catch { return .init(ok: false, text: "ERR download: couldn't save it: \(error.localizedDescription)") }
        return .init(ok: true, text: "Saved \(target.path)")
    }

    private func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "pdf": return "application/pdf"
        case "txt", "md": return "text/plain"
        case "csv": return "text/csv"
        case "json": return "application/json"
        case "zip": return "application/zip"
        default: return "application/octet-stream"
        }
    }
}
#endif
