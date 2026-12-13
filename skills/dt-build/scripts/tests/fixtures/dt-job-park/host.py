"""Disposable numeric-loopback host driven by an atomic fixture file."""
from __future__ import annotations

import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


def main() -> None:
    root = Path(sys.argv[1])

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_args: object) -> None:
            pass

        def respond(self, status: int, body: object) -> None:
            raw = json.dumps(body).encode()
            self.send_response(status)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(raw)))
            self.end_headers()
            try:
                self.wfile.write(raw)
            except (BrokenPipeError, ConnectionResetError):
                pass

        def do_GET(self) -> None:
            config = json.loads((root / 'config.json').read_text())
            with (root / 'gets.jsonl').open('a') as out:
                out.write(json.dumps({'path': self.path}) + '\n')
            if self.path == '/version':
                if config.get('version_hang'):
                    time.sleep(3)
                self.respond(config.get('version_status', 200), config['version'])
            else:
                self.respond(config.get('session_status', 200), config['session'])

        def do_POST(self) -> None:
            config = json.loads((root / 'config.json').read_text())
            data = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
            with (root / 'posts.jsonl').open('a') as out:
                out.write(json.dumps({'path': self.path, 'headers': dict(self.headers),
                                      'body': data, 'peer': self.client_address[0]}) + '\n')
            mode = config.get('post', 'ok')
            time.sleep(config.get('post_delay_sec', 0))
            if mode == 'hang':
                time.sleep(3)
            if mode == 'reset':
                self.connection.shutdown(2)
                self.connection.close()
                return
            if mode == '500':
                self.respond(500, {'detail': 'fixture rejection'})
            elif mode == 'not_admitted':
                self.respond(200, {'admission': 'not_admitted', 'request_id': data['request_id']})
            elif mode == 'no_receipt':
                self.respond(200, {})
            elif mode == 'queued':
                self.respond(200, {'delivered': False, 'queued': [{'id': data['request_id']}]})
            elif mode == 'queued_uncertain':
                self.respond(200, {'delivered': True, 'request_id': data['request_id'],
                                   'queued': [{'id': data['request_id'], 'uncertain': True}]})
            elif mode in ('sending', 'transport_accepted', 'handoff_uncertain'):
                self.respond(200, {'request_id': data['request_id'], 'delivered': False,
                                   'kind': 'handoff',
                                   'state': 'uncertain' if mode == 'handoff_uncertain' else mode})
            elif mode == 'uncertain':
                self.respond(200, {'delivered': False, 'queued': [],
                                   'status': 'may not have been delivered - check'})
            elif mode == 'uncertain_receipt':
                self.respond(200, {'delivered': True, 'request_id': data['request_id'],
                                   'queued': [{'id': data['request_id']}],
                                   'status': 'may not have been delivered - check'})
            else:
                self.respond(200, {'delivered': True, 'queued': []})

    server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    server.daemon_threads = True
    (root / 'port').write_text(str(server.server_port))
    server.serve_forever()


if __name__ == '__main__':
    main()
