import WebKit

/// A finite Blob belongs to its creating browser context. MediaSource objects
/// also use blob: URLs, but cannot be fetched this way and need a manifest.
@MainActor
final class WebVideoBlob {
    private weak var web: WKWebView?
    private let frame: WKFrameInfo?
    private let url: String
    private let page: URL
    private(set) var size: Int64 = 0
    let ownsURL: Bool

    init(web: WKWebView, frame: WKFrameInfo?, page: URL, url: String, ownsURL: Bool) {
        self.ownsURL = ownsURL
        self.web = web; self.frame = frame; self.page = page; self.url = url
    }

    deinit {
        guard ownsURL else { return }
        let url = url, frame = frame
        Task { @MainActor [weak web] in
            _ = try? await web?.callAsyncJavaScript("URL.revokeObjectURL(url)", arguments: ["url": url],
                                                    in: frame, contentWorld: FeatureWorld.world)
        }
    }

    private func read(start: Int64, end: Int64, probe: Bool) async throws -> String {
        try Task.checkCancellation()
        guard let web, web.url == page else { throw VideoError("The page containing this video was closed or changed.") }
        let script = #"""
            const r = await fetch(url, {headers: {Range: 'bytes=' + start + '-' + end}});
            const type = (r.headers.get('Content-Type') || '').split(';')[0].trim().toLowerCase();
            if (probe && type && !/^(?:video|audio)\//.test(type) &&
                !['application/octet-stream','binary/octet-stream','application/ogg','application/mp4','application/x-matroska'].includes(type)) {
                await r.body?.cancel();
                return 'non-media';
            }
            const range = r.headers.get('Content-Range') || '';
            const m = /^bytes (\d+)-(\d+)\/(\d+)$/.exec(range);
            if (r.status !== 206 || !m || Number(m[1]) !== start || Number(m[2]) !== end) {
                await r.body?.cancel();
                return '';
            }
            if (probe) { await r.body?.cancel(); return m[3]; }
            const bytes = new Uint8Array(await r.arrayBuffer());
            if (bytes.length !== end-start+1) return '';
            const parts = [];
            for (let i=0; i<bytes.length; i+=16384) parts.push(String.fromCharCode(...bytes.subarray(i,i+16384)));
            return btoa(parts.join(''));
            """#
        return try await web.callAsyncJavaScript(script, arguments: ["url": url, "start": start, "end": end, "probe": probe],
                                                 in: frame, contentWorld: FeatureWorld.world) as? String ?? ""
    }

    func available() async throws -> Bool {
        guard let result = try? await read(start: 0, end: 0, probe: true) else { return false }
        if result == "non-media" { throw VideoError("The page supplied a file type that is not supported as media.") }
        guard let size = Int64(result), size > 0 else { return false }
        self.size = size
        return true
    }

    func save(to file: URL, progress: (Int64, Int64) -> Void) async throws {
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw VideoError("Could not stage the video.") }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var offset: Int64 = 0
        while offset < size {
            let count = min(512 * 1024, size - offset)
            let chunk = try await read(start: offset, end: offset + count - 1, probe: false)
            guard let bytes = Data(base64Encoded: chunk), bytes.count == count else { throw VideoError("The page released this video before the download finished.") }
            try handle.write(contentsOf: bytes)
            offset += count
            progress(offset, size)
        }
    }
}
