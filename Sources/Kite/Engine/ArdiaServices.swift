import Foundation

/// The engine's C service calls and its event stream (Ardia's `chrome/browser/ardia/public/ac_engine.h`, Apache-2.0).
///
/// Next to its Objective-C classes the engine exports plain C functions, each
/// `void ac_<name>(const char *profile_dir, const char *args_json, ac_engine_reply_t reply, void *context)`:
/// `profile_dir` is a profile's directory (`ACProfile.path`), the arguments and the answer are JSON objects, and the
/// answer comes once, on the main thread (`{"error": "…"}` when the call failed). Calls that change state report
/// it through one global event sink (`ac_engine_set_event_sink`): a topic ("downloads.changed") and a JSON payload
/// that carries `profile` (the original profile's directory) and `offTheRecord`.
///
/// Kite owns that sink here and hands each topic to whoever subscribed to it, so features never set it themselves
/// (a second `ac_engine_set_event_sink` would take every other feature's events away).
@MainActor
enum ArdiaServices {
    typealias Reply = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void
    typealias Call = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, Reply, UnsafeMutableRawPointer?) -> Void
    typealias Event = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Void
    typealias SetSink = @convention(c) (Event?, UnsafeMutableRawPointer?) -> Void

    enum Failure: LocalizedError {
        case missing(String)
        case failed(String)
        var errorDescription: String? {
            switch self {
            case .missing(let name): "The engine has no \(name)"
            case .failed(let text): text
            }
        }
    }

    private static var symbols: [String: UnsafeMutableRawPointer] = [:]

    /// The engine framework's own handle: it is loaded RTLD_LOCAL (ChromiumShims), so its symbols aren't global.
    private static let engineHandle: UnsafeMutableRawPointer? = {
        guard let cls = NSClassFromString("ArdiaCoreEngine"), let image = class_getImageName(cls) else { return nil }
        return dlopen(image, RTLD_LAZY | RTLD_LOCAL | RTLD_NOLOAD)
    }()

    private static func symbol(_ name: String) -> UnsafeMutableRawPointer? {
        if let known = symbols[name] { return known }
        guard let handle = engineHandle, let found = dlsym(handle, name) else { return nil }
        symbols[name] = found
        return found
    }

    /// The engine exports `name` (e.g. "ac_downloads_list").
    static func has(_ name: String) -> Bool { ChromiumRuntime.shared.isStarted && symbol(name) != nil }

    /// Calls `ac_<name>` for `profile` with `args`; the engine's answer (an error answer throws).
    static func call(_ name: String, profile: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
        guard ChromiumRuntime.shared.isStarted, let pointer = symbol(name) else { throw Failure.missing(name) }
        let function = unsafeBitCast(pointer, to: Call.self)
        let json = ChromiumScripts.json(args)
        let answer: String = await withCheckedContinuation { continuation in
            let box = Unmanaged.passRetained(ReplyBox { continuation.resume(returning: $0) })
            let reply: Reply = { context, text in
                guard let context else { return }
                let box = Unmanaged<ReplyBox>.fromOpaque(context).takeRetainedValue()
                box.done(text.map { String(cString: $0) } ?? "{}")
            }
            profile.withCString { dir in json.withCString { args in function(dir, args, reply, box.toOpaque()) } }
        }
        let object = (answer.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
        if let error = object["error"] as? String { throw Failure.failed(error) }
        return object
    }

    private final class ReplyBox {
        let done: (String) -> Void
        init(_ done: @escaping (String) -> Void) { self.done = done }
    }

    // MARK: Events

    private static var subscribers: [(prefix: String, handler: @MainActor (String, [String: Any]) -> Void)] = []
    private static var sinkInstalled = false

    /// Calls `handler` with every event whose topic starts with `prefix` ("downloads."), from now on.
    static func subscribe(_ prefix: String, _ handler: @escaping @MainActor (_ topic: String, _ payload: [String: Any]) -> Void) {
        subscribers.append((prefix, handler))
        installSink()
    }

    private static func installSink() {
        guard !sinkInstalled, ChromiumRuntime.shared.isStarted, let pointer = symbol("ac_engine_set_event_sink") else { return }
        sinkInstalled = true
        let sink: Event = { _, topic, json in
            let topic = topic.map { String(cString: $0) } ?? ""
            let text = json.map { String(cString: $0) } ?? "{}"
            // The engine emits on its UI thread, which is the main thread.
            MainActor.assumeIsolated { ArdiaServices.deliver(topic, text) }
        }
        unsafeBitCast(pointer, to: SetSink.self)(sink, nil)
    }

    private static func deliver(_ topic: String, _ json: String) {
        guard let data = json.data(using: .utf8),
              let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        for subscriber in subscribers where topic.hasPrefix(subscriber.prefix) { subscriber.handler(topic, payload) }
    }
}
