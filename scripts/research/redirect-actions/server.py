import http.server, sys, json, threading
log = open(sys.argv[2], 'w')
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        log.write(json.dumps({'path': self.path, 'xtest': self.headers.get('X-Test'), 'referer': self.headers.get('Referer'), 'gpc': self.headers.get('Sec-GPC')}) + '\n'); log.flush()
        body = b''
        ctype = 'text/plain'
        if self.path.startswith('/page.html'):
            ctype = 'text/html'
            body = b"""<!doctype html><title>t</title><body><script>window.results={search:location.search}</script>
<script src="/ads.js?v=1"></script><script src="/gpt/pubads.js"></script>
<img src="/track.gif?fbclid=1&utm_source=x&keep=1">
<script>fetch('/hdr?x=1').then(r=>r.text()).then(t=>{results.hdr=t; document.title='done'}).catch(e=>{results.hdr='ERR '+e; document.title='done'})</script>"""
        elif self.path.startswith('/csp.html') or self.path.startswith('/frame.html'):
            ctype = 'text/html'
            body = b"""<!doctype html><title>t</title><body><script nonce="n1">window.results={search:location.search}</script>
<script src="/ads.js?v=2" nonce="n1"></script><script src="/gpt/pubads.js" nonce="n1"></script><img src="/track.gif?fbclid=2&keep=2">
<script nonce="n1">setTimeout(()=>{ if (parent!==window) parent.postMessage(JSON.stringify(results),'*'); document.title='done' }, 600)</script>"""
        elif self.path.startswith('/outer.html'):
            ctype = 'text/html'
            body = b"""<!doctype html><title>t</title><body><script>window.results={}; addEventListener('message', e => { results.frame = JSON.parse(e.data) })</script><iframe src="http://localhost:PORT/frame.html?fbclid=9&keep=9"></iframe>""".replace(b'PORT', sys.argv[1].encode())
        elif self.path.startswith('/ads.js'): ctype = 'text/javascript'; body = b"window.results.ads='REAL ad script ran';"
        elif self.path.startswith('/gpt/'): ctype = 'text/javascript'; body = b"window.results.gpt='REAL gpt ran';"
        elif self.path.startswith('/hdr'): body = ('xtest=' + str(self.headers.get('X-Test'))).encode()
        self.send_response(200); self.send_header('Content-Type', ctype); self.send_header('Content-Length', str(len(body))); self.send_header('Cache-Control', 'no-store')
        if self.path.startswith('/csp.html'): self.send_header('Content-Security-Policy', "script-src 'nonce-n1' 'self'")
        self.end_headers(); self.wfile.write(body)
http.server.ThreadingHTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
