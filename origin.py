import ssl
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


PAGES = {
    '/guide/index.html': 'CTF DOCS: public demo guide',
    '/guide/private.html': 'CTF DOCS: private demo guide',
}


class Origin(BaseHTTPRequestHandler):
    def do_GET(self):
        page = PAGES.get(self.path)
        if page is None:
            self.send_error(404)
            return
        body = (page + '\n').encode()
        self.send_response(200)
        self.send_header('Content-Type', 'text/plain; charset=utf-8')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)


server = ThreadingHTTPServer(('0.0.0.0', 443), Origin)
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain('/pki/origin.crt', '/pki/origin.key')
server.socket = tls.wrap_socket(server.socket, server_side=True)
server.serve_forever()
