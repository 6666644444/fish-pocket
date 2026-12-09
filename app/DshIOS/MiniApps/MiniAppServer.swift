import CryptoKit
import Foundation
import JavaScriptCore
import UniformTypeIdentifiers
import WebKit

/// Serves one app at `fishapp://<id>/`: its own files, nothing above its folder, and no other app.
/// The user's opening serves its published copy (`MiniAppPublisher`), compiled already. The agent's
/// browser has one that serves every app's working copy (`preview`), compiled as it is asked for,
/// so the agent sees what it just wrote; there the page keeps the browser's storage, not the user's.
/// JSX and TypeScript are compiled on the way out (Sucrase, in JavaScriptCore), so the agent writes
/// no build step. `react`, `react-dom` and `react/jsx-runtime` come from the app bundle
/// (MiniApps/Runtime, built by scripts/build-mini-app-runtime.sh) through an import map put at the
/// top of the page, beside a script that reports errors to the app.
final class MiniAppServer: NSObject, WKURLSchemeHandler {
    static let scheme = "fishapp"
    /// The message handler the page's error script posts to.
    static let messageName = "fishapp"
    static let draftMessageName = "fireflyAgentDraft"
    static let storageMessageName = "fireflyAppStorage"
    static let agentMessageName = "fireflyAppAgent"
    static let deviceMessageName = "fireflyAppDevice"
    // Installed before page code in every frame. Only the published top-level
    // document can call the native bridge; an embedded frame always gets denial.
    static let geolocationAPI = """
    (() => {
        const topLevel = window === window.top;
        const watches = new Map();
        let nextWatch = 0;
        const error = (code, message) => Object.freeze({code, message, PERMISSION_DENIED: 1, POSITION_UNAVAILABLE: 2, TIMEOUT: 3});
        const start = (success, failure, options, cleanup = () => {}) => {
            if (typeof success !== 'function') throw new TypeError('Expected a geolocation success callback');
            const timeout = options?.timeout == null ? 4294967295 : Math.max(0, Math.min(4294967295, Number(options.timeout) || 0));
            let finished = false, timer;
            const stop = () => {
                if (finished) return false;
                finished = true;
                clearTimeout(timer);
                cleanup();
                return true;
            };
            const fail = (code, message) => { if (stop() && typeof failure === 'function') failure(error(code, message)); };
            const location = topLevel ? window.fishpocket?.location : null;
            const accuracy = options?.enableHighAccuracy ? 'precise' : 'approximate';
            if (!location) queueMicrotask(() => fail(1, 'Location permission denied'));
            else if (timeout === 0) queueMicrotask(() => fail(3, 'Location request timed out'));
            else {
                if (timeout < 2147483647) timer = setTimeout(() => fail(3, 'Location request timed out'), timeout);
                location.getCurrent({accuracy}).then(position => {
                    if (!stop()) return;
                    const {latitude, longitude, accuracy, altitude, timestamp} = position;
                    success({coords: {latitude, longitude, accuracy, altitude, altitudeAccuracy: null, heading: null, speed: null}, timestamp});
                }, reason => {
                    const denied = String(reason?.message ?? reason).includes('Location permission denied');
                    fail(denied ? 1 : 2, denied ? 'Location permission denied' : 'Position unavailable');
                });
            }
            return stop;
        };
        const api = Object.freeze({
            getCurrentPosition(success, failure, options) { start(success, failure, options); },
            watchPosition(success, failure, options) {
                const id = ++nextWatch;
                watches.set(id, start(success, failure, options, () => watches.delete(id)));
                return id;
            },
            clearWatch(id) { watches.get(id)?.(); }
        });
        Object.defineProperty(navigator, 'geolocation', { value: api, configurable: false });
    })();
    """
    static func sdkSource(deviceCapabilities: [String]) -> String {
        let names = deviceCapabilities.filter { ["vibrate", "screen", "camera", "location", "locationPrecise", "calendar", "photos"].contains($0) }
        let literals = names.map { "'\($0)'" }.joined(separator: ",")
        return storageAPI.replacingOccurrences(of: "/* device-capabilities */", with: literals)
    }
    static let storageAPI = """
    (() => {
        const call = async (method, key, value) => {
            const body = { method };
            if (method !== 'keys' && method !== 'watch' && method !== 'changes') {
                if (typeof key !== 'string' || !/^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,79}$/.test(key) || key.includes('\\n')) {
                    throw new TypeError('Invalid storage key');
                }
                body.key = key;
            }
            if (method === 'set') {
                body.json = JSON.stringify(value);
                if (typeof body.json !== 'string' || body.json.length > 262144) throw new TypeError('Invalid storage value');
            }
            return JSON.parse(await window.webkit.messageHandlers.\(storageMessageName).postMessage(body));
        };
        const listeners = new Set();
        let timer, running = false, generation = 0;
        let pendingChanges = [];
        const visible = () => listeners.size > 0 && document.visibilityState === 'visible';
        const schedule = () => {
            clearTimeout(timer);
            if (visible() && !running) timer = setTimeout(poll, 1000);
        };
        const poll = async () => {
            if (!visible() || running) return;
            const version = generation;
            running = true;
            try {
                if (!pendingChanges.length) {
                    const changes = await call('changes');
                    if (version !== generation) return;
                    // Native has advanced its cursor. Keep this bounded batch until visible.
                    pendingChanges = changes;
                }
                while (version === generation && visible() && pendingChanges.length) {
                    const change = pendingChanges.shift();
                    for (const listen of [...listeners]) {
                        if (!listeners.has(listen)) continue;
                        try { listen(change); } catch (error) { console.error(error); }
                    }
                }
            } catch (error) {
                if (version === generation && String(error).includes('Storage unavailable for this page')) {
                    listeners.clear();
                    document.removeEventListener('visibilitychange', visibilityChanged);
                }
            }
            finally { running = false; schedule(); }
        };
        const visibilityChanged = () => {
            if (visible() && pendingChanges.length) void poll();
            else schedule();
        };
        const onChange = fn => {
            if (typeof fn !== 'function') throw new TypeError('Expected a storage listener');
            const listen = change => fn(change);
            listeners.add(listen);
            if (listeners.size === 1) {
                document.addEventListener('visibilitychange', visibilityChanged);
                call('watch').then(schedule, () => {});
            }
            return () => {
                listeners.delete(listen);
                if (!listeners.size) {
                    generation++;
                    pendingChanges = [];
                    clearTimeout(timer);
                    document.removeEventListener('visibilitychange', visibilityChanged);
                }
            };
        };
        const sdk = { storage: Object.freeze({
            get: (key) => call('get', key), set: (key, value) => call('set', key, value),
            remove: (key) => call('remove', key), keys: () => call('keys'), onChange
        }) };
        const agent = window.webkit?.messageHandlers?.\(agentMessageName);
        if (agent) {
            const invoke = async body => JSON.parse(await agent.postMessage(body));
            const validSession = id => typeof id === 'string' && id.length > 0 && id.length <= 160;
            let statusSequence = 0;
            const statusListeners = new Map();
            const notify = (id, phase) => {
                const callback = statusListeners.get(id);
                if (!callback) return;
                try { callback(phase); } catch (error) { console.error(error); }
            };
            Object.defineProperty(window, '__fireflyMiniAppAgentStatus', { value: notify });
            const send = async (method, prompt, options) => {
                if (typeof prompt !== 'string' || !prompt.trim() || prompt.length > 12000) throw new TypeError('Invalid Agent prompt');
                const session = options?.session ?? null;
                if (session !== null && !validSession(session)) throw new TypeError('Invalid Agent session');
                const body = { method, prompt, session };
                if (method !== 'run') return invoke(body);
                const id = typeof options?.onStatus === 'function' ? String(++statusSequence) : null;
                if (id !== null) {
                    statusListeners.set(id, options.onStatus);
                    body.statusID = id;
                }
                try {
                    const result = await invoke(body);
                    if (id !== null) notify(id, 'completed');
                    if (typeof options?.onProgress === 'function' && typeof result.reply === 'string') {
                        try { options.onProgress(result.reply, result.session); } catch (error) { console.error(error); }
                    }
                    return result;
                } finally { if (id !== null) statusListeners.delete(id); }
            };
            sdk.agent = Object.freeze({ start: (prompt, options) => send('start', prompt, options),
                run: (prompt, options) => send('run', prompt, options),
                sessions: () => invoke({ method: 'sessions' }),
                open: async session => {
                    if (!validSession(session)) throw new TypeError('Invalid Agent session');
                    await invoke({ method: 'open', session });
                }
            });
        }
        const device = window.webkit?.messageHandlers?.\(deviceMessageName);
        const capabilities = [/* device-capabilities */];
        if (device && capabilities.includes('vibrate')) {
            sdk.vibrate = Object.freeze({ short: async (style = 'medium') => {
                if (!['light', 'medium', 'heavy'].includes(style)) throw new TypeError('Invalid vibration style');
                await device.postMessage({ method: 'vibrate.short', style });
            }, long: async () => { await device.postMessage({ method: 'vibrate.long' }); } });
        }
        if (device && capabilities.includes('screen')) {
            sdk.screen = Object.freeze({ keepOn: async (on = true) => {
                if (typeof on !== 'boolean') throw new TypeError('Expected a screen setting');
                await device.postMessage({ method: 'screen.keepOn', on });
            } });
        }
        if (device && capabilities.includes('camera')) {
            sdk.camera = Object.freeze({ scanCode: async () => device.postMessage({ method: 'camera.scanCode' }) });
        }
        if (device && (capabilities.includes('location') || capabilities.includes('locationPrecise'))) {
            sdk.location = Object.freeze({ getCurrent: async (options) => {
                const accuracy = options?.accuracy ?? 'approximate';
                if (accuracy !== 'approximate' && accuracy !== 'precise') throw new TypeError('Invalid location accuracy');
                const permission = accuracy === 'precise' ? 'locationPrecise' : 'location';
                if (!capabilities.includes(permission)) throw new Error('Location permission denied');
                return device.postMessage({ method: 'location.getCurrent', accuracy });
            } });
        }
        if (device && capabilities.includes('calendar')) {
            const seconds = value => {
                const milliseconds = typeof value === 'number' ? value : typeof value === 'string' ? Date.parse(value)
                    : value instanceof Date ? value.getTime() : NaN;
                const time = milliseconds / 1000;
                if (!Number.isFinite(time) || time < -62135596800 || time > 253402300799) throw new TypeError('Invalid calendar date');
                return time;
            };
            sdk.calendar = Object.freeze({ getEvents: async range => {
                const from = seconds(range?.from), to = seconds(range?.to);
                if (to <= from || to - from > 31 * 86400) throw new RangeError('Expected a positive range of at most 31 days');
                return device.postMessage({ method: 'calendar.getEvents', from, to });
            }, addEvent: async event => {
                const title = event?.title;
                if (typeof title !== 'string' || !title.trim() || title.length > 512) throw new TypeError('Invalid calendar title');
                const body = { method: 'calendar.addEvent', title, start: seconds(event.start) };
                if (event.end != null) {
                    body.end = seconds(event.end);
                    if (body.end <= body.start) throw new RangeError('Event end must follow its start');
                }
                if (event.allDay != null) {
                    if (typeof event.allDay !== 'boolean') throw new TypeError('Invalid all-day setting');
                    body.allDay = event.allDay;
                }
                for (const [key, limit] of [['location', 512], ['notes', 4000]]) {
                    const value = event[key];
                    if (value == null) continue;
                    if (typeof value !== 'string' || value.length > limit) throw new TypeError('Invalid calendar ' + key);
                    body[key] = value;
                }
                return device.postMessage(body);
            } });
        }
        if (device && capabilities.includes('photos')) {
            const limit = 50 * 1024 * 1024;
            let saving = false;
            const fetchBlob = async url => {
                const response = await fetch(url, { signal: AbortSignal.timeout(30000) });
                if (!response.ok || !response.body) throw new Error('Could not read photo source');
                const reader = response.body.getReader(), chunks = [];
                let length = 0;
                try {
                    while (true) {
                        const { done, value } = await reader.read();
                        if (done) break;
                        length += value.byteLength;
                        if (length > limit) throw new RangeError('Photo source exceeds 50 MiB');
                        chunks.push(value);
                    }
                } finally {
                    try { await reader.cancel(); } catch { /* original fetch error remains */ }
                    reader.releaseLock();
                }
                return new Blob(chunks, { type: response.headers.get('Content-Type') ?? '' });
            };
            sdk.photos = Object.freeze({ save: async source => {
                if (saving) throw new Error('A photo save is already in progress');
                saving = true;
                try {
                    let blob;
                    if (source instanceof Blob) blob = source;
                    else if (typeof HTMLCanvasElement !== 'undefined' && source instanceof HTMLCanvasElement) {
                        if (source.width * source.height > 16000000) throw new RangeError('Canvas exceeds 16 megapixels');
                        blob = await new Promise(resolve => source.toBlob(resolve, 'image/png'));
                    } else if (typeof source === 'string' && source) blob = await fetchBlob(source);
                    else throw new TypeError('Expected a Blob, File, canvas, or URL');
                    if (!blob?.size || blob.size > limit) throw new RangeError('Expected a photo source of at most 50 MiB');
                    const dataURL = await new Promise((resolve, reject) => {
                        const reader = new FileReader();
                        reader.onload = () => resolve(reader.result);
                        reader.onerror = reader.onabort = () => reject(new Error('Could not read photo source'));
                        reader.readAsDataURL(blob);
                    });
                    return await device.postMessage({ method: 'photos.save', data: dataURL.slice(dataURL.indexOf(',') + 1),
                        type: blob.type.split(';', 1)[0] });
                } finally { saving = false; }
            } });
        }
        window.fishpocket = Object.freeze(sdk);
    })();
    """
    static let draftAPI = """
    window.fireflyMiniApp = Object.freeze({ requestAgentDraft(text) {
        if (typeof text !== 'string' || text.length > 500 || !text.trim()) return false;
        window.webkit.messageHandlers.\(draftMessageName).postMessage(text);
        return true;
    }});
    """

    static func agentDraft(_ text: String) -> String? {
        guard text.utf16.count <= 500 else { return nil }
        let draft = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return draft.isEmpty ? nil : draft
    }

    static func permitsAgentDraft(manifest: Data) -> Bool {
        permissionReason("agentDraft", in: manifest) != nil
    }

    /// Read only the requested capability. Another capability's localized
    /// declaration must not remove a valid Agent draft declaration.
    static func permissionReason(_ permission: String, in manifest: Data) -> String? {
        guard manifest.count <= 64 * 1024,
              let root = (try? JSONSerialization.jsonObject(with: manifest)) as? [String: Any],
              let permissions = root["permissions"] as? [String: Any],
              let reason = permissions[permission] as? String,
              !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              reason.utf16.count <= 500 else { return nil }
        return reason
    }

    static func permitsAgentDraft(in folder: URL) -> Bool {
        agentDraftPublication(in: folder) != nil
    }

    static func agentDraftPublication(in folder: URL) -> String? {
        permissionDeclaration("agentDraft", in: folder)?.publication
    }

    /// A declaration identifies the text the user is being asked to approve,
    /// the capability and the exact app folder and published revision.
    struct PermissionDeclaration: Equatable {
        let capability: String
        let reason: String
        let folder: URL
        let publication: String

        func isCurrent() -> Bool {
            MiniAppServer.permissionDeclaration(capability, in: folder) == self
        }
    }

    static func permissionDeclaration(_ capability: String, in folder: URL) -> PermissionDeclaration? {
        guard let snapshot = readPublication(in: folder, includingManifest: true),
              let manifest = snapshot.manifest, let reason = permissionReason(capability, in: manifest) else { return nil }
        return PermissionDeclaration(capability: capability, reason: reason, folder: folder, publication: snapshot.digest)
    }

    static func publication(in folder: URL) -> String? {
        readPublication(in: folder, includingManifest: false)?.digest
    }

    private static func readPublication(in folder: URL, includingManifest: Bool) -> (digest: String, manifest: Data?)? {
        func boundedFile(_ name: String, in snapshot: URL, limit: Int) -> Data? {
            guard let file = MiniAppFiles.regularFile(name, in: snapshot),
                  let handle = try? FileHandle(forReadingFrom: file) else { return nil }
            defer { try? handle.close() }
            guard let bytes = try? handle.read(upToCount: limit + 1), bytes.count <= limit else { return nil }
            return bytes
        }
        guard let published = MiniAppPublisher.served(folder),
              let before = boundedFile("build.json", in: published, limit: 4096) else { return nil }
        let manifest = includingManifest ? boundedFile("app.json", in: published, limit: 64 * 1024) : nil
        guard !includingManifest || (manifest != nil && boundedFile("app.json", in: published, limit: 64 * 1024) == manifest),
              MiniAppPublisher.served(folder) == published,
              boundedFile("build.json", in: published, limit: 4096) == before else { return nil }
        var digest = SHA256()
        digest.update(data: before)
        digest.update(data: Data([0]))
        if let manifest { digest.update(data: manifest) }
        return (digest.finalize().map { String(format: "%02x", $0) }.joined(), manifest)
    }

    static func acceptsPageMessage(appId: String, isMainFrame: Bool, scheme: String, host: String) -> Bool {
        isMainFrame && scheme == Self.scheme && host == appId && MiniApp.validId(appId)
    }

    /// The one app this server is for; nil in the agent's browser, which may open any.
    let appId: String?
    /// The native bridge authorizes this opened folder, so the server must not
    /// follow a later catalog lookup to a different folder for the same app ID.
    private let appFolder: URL?
    private let sourceFolder: (String) -> URL?
    private let queue = DispatchQueue(label: "fishapp.server", qos: .userInitiated)
    /// Tasks WebKit stopped: answering them would throw.
    private var stopped = Set<ObjectIdentifier>()

    init(app: MiniApp, sourceFolder: @escaping (String) -> URL? = MiniAppStore.folder) {
        appId = app.id
        appFolder = app.folder
        self.sourceFolder = sourceFolder
    }

    override init() {
        appId = nil
        appFolder = nil
        sourceFolder = MiniAppStore.folder
    }

    /// For the agent's browser: every app, each at its own address.
    @MainActor static let preview = MiniAppServer()
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        let id = ObjectIdentifier(task)
        queue.async { [self] in
            let response = respond(to: url)
            DispatchQueue.main.async { [self] in
                guard !stopped.contains(id) else { stopped.remove(id); return }
                let http = HTTPURLResponse(url: url, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: [
                    "Content-Type": response.type,
                    "Content-Length": String(response.body.count),
                    "Cache-Control": "no-store",
                ])!
                task.didReceive(http)
                task.didReceive(response.body)
                task.didFinish()
            }
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        stopped.insert(ObjectIdentifier(task))
    }

    struct Response {
        var status = 200
        var type: String
        var body: Data

        static func text(_ text: String, type: String, status: Int = 200) -> Response {
            Response(status: status, type: "\(type); charset=utf-8", body: Data(text.utf8))
        }

        static let notFound = text("Not found", type: "text/plain", status: 404)
    }

    func respond(to url: URL, sourceFolder resolve: ((String) -> URL?)? = nil) -> Response {
        guard let host = url.host(), MiniApp.validId(host), appId == nil || host == appId,
              let source = (resolve ?? sourceFolder)(host),
              appFolder == nil || source == appFolder else { return .notFound }
        // The normal opening tries to publish first. If that failed, never load the draft
        // into the user's WebView and persistent storage. Drafts belong to the preview.
        let published = appId == nil ? nil : MiniAppPublisher.served(source)
        guard appId == nil || published != nil else { return .notFound }
        let folder = published ?? source
        let path = url.path(percentEncoded: false)
        guard !path.split(separator: "/").contains(where: {
            String($0).caseInsensitiveCompare(MiniAppStorage.folderName) == .orderedSame
        }) else { return .notFound }
        let asModule = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "module" } == true

        if path.hasPrefix("/__fishapp/") { return runtime(String(path.dropFirst("/__fishapp/".count))) }
        if path == "/" || path.isEmpty { return entry(in: folder) }

        let relative = String(decoding: path.utf8.drop { $0 == 0x2F }, as: UTF8.self)
        guard let item = MiniAppFiles.item(relative, in: folder) else { return .notFound }
        if item.isDirectory {
            guard let index = MiniAppFiles.regularFile(relative + "/index.html", in: folder),
                  let data = try? Data(contentsOf: index) else { return .notFound }
            return .text(Self.inject(String(decoding: data, as: UTF8.self)), type: "text/html")
        }
        let file = item.url
        guard let data = try? Data(contentsOf: file) else { return .notFound }
        let ext = file.pathExtension.lowercased()
        let text = { String(decoding: data, as: UTF8.self) }

        // `import './style.css'` and `import data from './data.json'` (the compiler marks them).
        if asModule && ext == "css" {
            let css = Self.jsString(text())
            return .text("const s=document.createElement('style');s.textContent=\(css);document.head.appendChild(s);export default \(css);", type: "text/javascript")
        }
        if asModule && ext == "json" {
            return .text(Self.jsonModule(text()), type: "text/javascript")
        }
        switch ext {
        case "html", "htm":
            return .text(Self.inject(text()), type: "text/html")
        case "jsx", "tsx", "ts", "js":
            if published != nil || file.lastPathComponent.hasSuffix(".min.js") { return .text(text(), type: "text/javascript") }
            return .text(MiniAppCompiler.shared.module(text(), file: file.lastPathComponent), type: "text/javascript")
        default:
            let type = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
            return Response(type: type, body: data)
        }
    }

    /// `index.html`, or a page that renders the component `App.jsx` (or .tsx…) exports.
    private func entry(in folder: URL) -> Response {
        if let entry = MiniApp.htmlEntry(in: folder), let data = try? Data(contentsOf: entry) {
            return .text(Self.inject(String(decoding: data, as: UTF8.self)), type: "text/html")
        }
        guard let component = MiniApp.componentEntry(in: folder)?.lastPathComponent else { return .notFound }
        let page = """
        <!doctype html>
        <html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
        <style>html{-webkit-text-size-adjust:100%}body{margin:0;font-family:-apple-system,system-ui,sans-serif}</style>
        </head><body><div id="root"></div>
        <script type="module">
        import { createElement } from 'react';
        import { createRoot } from 'react-dom/client';
        import App from './\(component)';
        createRoot(document.getElementById('root')).render(createElement(App));
        </script></body></html>
        """
        return .text(Self.inject(page), type: "text/html")
    }

    private func runtime(_ name: String) -> Response {
        guard name.hasPrefix("miniapp-"), name.hasSuffix(".js"),
              let url = Bundle.main.url(forResource: String(name.dropLast(3)), withExtension: "js"),
              let data = try? Data(contentsOf: url) else { return .notFound }
        return Response(type: "text/javascript; charset=utf-8", body: data)
    }

    /// The import map and the error reporter, first thing in `<head>`: an import map must come
    /// before any module script.
    static func inject(_ html: String) -> String {
        let imports = [
            "react": "/__fishapp/miniapp-react.js",
            "react-dom": "/__fishapp/miniapp-react-dom.js",
            "react-dom/client": "/__fishapp/miniapp-react-dom-client.js",
            "react/jsx-runtime": "/__fishapp/miniapp-jsx-runtime.js",
            "react/jsx-dev-runtime": "/__fishapp/miniapp-jsx-runtime.js",
        ]
        let map = String(decoding: try! JSONSerialization.data(withJSONObject: ["imports": imports], options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        let head = """
        <script type="importmap">\(map)</script>
        <script>(function(){
        var post=function(m){console.error(String(m));try{window.webkit.messageHandlers.\(messageName).postMessage(String(m).slice(0,2000))}catch(e){}};
        var own=function(f){return f&&f.indexOf('/__fishapp/')<0};
        var at=function(err,file,line){
        var frames=String(err&&err.stack||'').split('\\n');
        for(var i=0;i<frames.length;i++){var m=frames[i].match(/fishapp:\\/\\/[^/]+(\\/[^:?]+)[^:]*:(\\d+)/);if(m&&own(m[1]))return ' ('+m[1].slice(1)+':'+m[2]+')'}
        var path=file?file.replace(/^fishapp:\\/\\/[^/]+/,''):'';
        return own(path)&&path!=='/'?' ('+path.slice(1)+(line?':'+line:'')+')':''};
        window.addEventListener('error',function(e){
        var t=e.target;
        if(t&&t!==window&&(t.src||t.href)){post('无法加载 '+(t.src||t.href));return}
        post((e.error&&e.error.message||e.message||'Error')+at(e.error,e.filename,e.lineno))},true);
        window.addEventListener('unhandledrejection',function(e){var r=e.reason;post((r&&r.message||String(r))+at(r))});
        })();</script>
        """
        if let range = html.range(of: "<head[^>]*>", options: [.regularExpression, .caseInsensitive]) {
            return html.replacingCharacters(in: range, with: html[range] + head)
        }
        if let range = html.range(of: "<html[^>]*>", options: [.regularExpression, .caseInsensitive]) {
            return html.replacingCharacters(in: range, with: html[range] + "<head>" + head + "</head>")
        }
        return head + html
    }

    static func jsString(_ text: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: [text], options: [.withoutEscapingSlashes])
        return String(decoding: data.dropFirst().dropLast(), as: UTF8.self)
    }

    private static func jsonModule(_ text: String) -> String {
        // Import JSON with JSON semantics, including literal keys such as __proto__.
        // Interpolating the file as an expression instead evaluates JavaScript.
        "export default JSON.parse(\(jsString(text)));"
    }
}

/// JSX and TypeScript to the JavaScript WebKit runs, with Sucrase (MiniApps/Runtime). One context,
/// on one queue; the output is kept per file until the source changes.
final class MiniAppCompiler: @unchecked Sendable {
    static let shared = MiniAppCompiler()

    struct Failure: Error { let message: String }

    private let lock = NSLock()
    private var context: JSContext?
    private var cache: [String: String] = [:]

    /// Initialize JavaScriptCore before Node starts. Its first initialization enumerates
    /// the process environment; doing it on the worker races with the engine's setenv calls.
    /// Keep the slower Sucrase parsing on the worker.
    func warmUp() {
        let preparedContext = JSContext()
        DispatchQueue.global(qos: .utility).async { [self, preparedContext] in
            lock.lock()
            defer { lock.unlock() }
            if context == nil { _ = load(preparedContext) }
        }
    }

    /// The module WebKit runs for `source`: compiled, or one that throws the compiler's error, so
    /// the page reports it as any other.
    func module(_ source: String, file: String) -> String {
        switch compile(source, file: file) {
        case .success(let code): return code
        case .failure(let error):
            return "throw new SyntaxError(\(MiniAppServer.jsString("\(file): \(error.message)")));"
        }
    }

    /// Compiled files, kept across launches: an app opens without compiling what has not changed.
    private static let diskCache: URL = {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: "miniapp-compiled", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()

    func compile(_ source: String, file: String) -> Result<String, Failure> {
        lock.lock()
        defer { lock.unlock() }
        let key = "\(file)\u{0}\(source)"
        if let hit = cache[key] { return .success(hit) }
        let stored = Self.diskCache.appending(path: SHA256.hash(data: Data((Self.version + key).utf8)).map { String(format: "%02x", $0) }.joined() + ".js")
        if let data = try? Data(contentsOf: stored) {
            let code = String(decoding: data, as: UTF8.self)
            cache[key] = code
            return .success(code)
        }
        guard let context = context ?? load() else { return .failure(Failure(message: "compiler unavailable")) }
        let ext = (file as NSString).pathExtension.lowercased()
        let transforms = ext == "ts" || ext == "tsx" ? ["jsx", "typescript"] : ["jsx"]
        context.exception = nil
        let result = context.objectForKeyedSubscript("sucrase")?.objectForKeyedSubscript("transform")?.call(withArguments: [
            source, ["transforms": transforms, "jsxRuntime": "automatic", "production": true, "filePath": file] as [String: Any],
        ])
        if let exception = context.exception {
            context.exception = nil
            return .failure(Failure(message: exception.toString()))
        }
        guard let code = result?.objectForKeyedSubscript("code")?.toString() else { return .failure(Failure(message: "no output")) }
        let marked = Self.markAssetImports(code)
        if cache.count > 200 { cache.removeAll() }
        cache[key] = marked
        try? Data(marked.utf8).write(to: stored, options: .atomic)
        return .success(marked)
    }

    /// Part of each cache entry's name and of a published copy's fingerprint: a change to how files
    /// are compiled starts the cache over and publishes every app again.
    static let version = "sucrase-3.35.1-1\u{0}"

    private func load(_ preparedContext: JSContext? = nil) -> JSContext? {
        guard let url = Bundle.main.url(forResource: "miniapp-sucrase", withExtension: "js"),
              let script = try? String(contentsOf: url, encoding: .utf8),
              let context = preparedContext ?? JSContext() else { return nil }
        context.evaluateScript(script)
        guard context.exception == nil else { return nil }
        self.context = context
        return context
    }

    /// Relative `.css` and `.json` imports become modules the server writes (`?module`).
    static func markAssetImports(_ code: String) -> String {
        let pattern = #"((?:\bfrom|\bimport)\s*)(["'])(\.{1,2}/[^"'?]+\.(?:css|json))\2"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return code }
        return regex.stringByReplacingMatches(in: code, range: NSRange(code.startIndex..., in: code), withTemplate: "$1$2$3?module$2")
    }
}
