#!/usr/bin/env python3
"""FileWeave local Mac bridge: authenticated, certificate-pinned HTTPS; no cloud service."""
import argparse
import contextlib
import fcntl
import hashlib
import hmac
import json
import ipaddress
import sys
import os
from pathlib import Path
import re
import secrets
import selectors
import shutil
import socket
import ssl
import subprocess
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit, parse_qs, urlencode
from pairing import Pairing
from tailnet_discovery import TAILNET_IPV4, TailnetDiscovery

MAX_FILE = 8 * 1024**3
MAX_TEXT = 256 * 1024
MAX_CSR = 8 * 1024
MAX_EVENT_BODY = 2048
MAX_EVENTS = 200


class MacClipboard:
    def read(self):
        return subprocess.run(['/usr/bin/pbpaste'], check=True, stdout=subprocess.PIPE).stdout.decode('utf-8')

    def write(self, value):
        subprocess.run(['/usr/bin/pbcopy'], input=value.encode('utf-8'), check=True)


class Bridge(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, address, state, clipboard=None, downloads=None, notify_parent=None):
        self.notify_parent = notify_parent or (lambda event: None)
        self.state = Path(state)
        self.state.mkdir(parents=True, exist_ok=True, mode=0o700)
        os.chmod(self.state, 0o700)
        self.shared = self.state / 'shared'
        self.downloads = Path(downloads) if downloads is not None else self.state / 'downloads-test'
        self.transfer_history = self.state / 'transfer-history.jsonl'
        # Real-time "folder updated" events from the phone's folder share, consumed by the
        # menu bar app which polls this file instead of polling the phone.
        self.folder_events = self.state / 'folder-events.jsonl'
        self.shared.mkdir(exist_ok=True)
        self.downloads.mkdir(parents=True, exist_ok=True)
        self.migrate_legacy_inbox()
        self.clipboard = clipboard or MacClipboard()
        self.clipboard_lock = threading.Lock()
        # Bounded, memory-only history. Clipboard contents are never persisted.
        self.received_clipboard = None
        self.received_clipboards = []
        self.events_lock = threading.Lock()
        self.peers_lock = threading.Lock()
        self.active_peers = {}
        self.tailnet = TailnetDiscovery()
        credentials = self.state / 'credentials.json'
        if credentials.exists():
            self.token = json.loads(credentials.read_text())['token']
        else:
            self.token = secrets.token_urlsafe(32)
            credentials.write_text(json.dumps({'token': self.token}))
        os.chmod(credentials, 0o600)
        self.cert = self.state / 'certificate.pem'
        key = self.state / 'private-key.pem'
        if not self.cert.exists() or not key.exists():
            with self._restrictive_umask():
                subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:3072', '-nodes', '-days', '365',
                                '-subj', '/CN=FileWeave', '-addext', 'subjectAltName=DNS:localhost,IP:127.0.0.1',
                                '-addext', 'extendedKeyUsage=serverAuth',
                                '-keyout', str(key), '-out', str(self.cert)],
                               check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        os.chmod(key, 0o600)
        der = ssl.PEM_cert_to_DER_cert(self.cert.read_text())
        self.pin = hashlib.sha256(der).hexdigest()
        self.pairings = Pairing(self.state, self.pin, lambda: self.notify_parent(b"p"))
        self.folder_lock = threading.Lock()
        super().__init__(address, Handler)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        ctx.load_cert_chain(str(self.cert), str(key))
        self.socket = ctx.wrap_socket(self.socket, server_side=True)

    def unique_download_target(self, name):
        target = self.downloads / name
        if not target.exists() and not target.is_symlink():
            return target
        source = Path(name)
        stem, suffix = source.stem, source.suffix
        number = 2
        while True:
            candidate = self.downloads / f'{stem} {number}{suffix}'
            if not candidate.exists() and not candidate.is_symlink():
                return candidate
            number += 1

    def record_transfer(self, name, path=None, status='completed', source='phone'):
        event = {'id': secrets.token_hex(16), 'time': time.time(), 'name': name,
                 'path': str(path) if path is not None else None,
                 'status': status, 'source': source}
        encoded = (json.dumps(event, ensure_ascii=False, separators=(',', ':')) + '\n').encode('utf-8')
        descriptor = os.open(self.transfer_history, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX)
            os.write(descriptor, encoded)
        finally:
            fcntl.flock(descriptor, fcntl.LOCK_UN)
            os.close(descriptor)
        self.notify_parent(b"t")

    def migrate_legacy_inbox(self):
        legacy = self.state / 'inbox'
        if not legacy.is_dir():
            return
        for item in legacy.iterdir():
            if item.name.startswith(('.incoming-', '.fileweave-incoming-')):
                continue
            try:
                target = self.unique_download_target(item.name)
                shutil.move(str(item), str(target))
                self.record_transfer(target.name, target, source='legacy-inbox')
            except OSError:
                continue
        try:
            legacy.rmdir()
        except OSError:
            pass

    def pairing(self, host):
        return 'fileweave://pair?' + urlencode({'host': host, 'port': self.server_port, 'pin': self.pin, 'token': self.token})

    def status(self):
        status = {'protocol': 1, 'name': socket.gethostname(), 'maxFileBytes': MAX_FILE}
        host = self.tailnet.host()
        if host:
            status['tailnetHost'] = host
        return status

    def folder_ca(self):
        # A dedicated CA for phone folder-share certificates; its key never leaves this Mac.
        cert, key = self.state / 'folder-ca.crt', self.state / 'folder-ca.key'
        with self.folder_lock:
            if not cert.exists() or not key.exists():
                with self._restrictive_umask():
                    subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:3072', '-nodes', '-days', '3650',
                                    '-subj', '/CN=FileWeave Folder CA',
                                    '-addext', 'basicConstraints=critical,CA:TRUE',
                                    '-addext', 'keyUsage=critical,keyCertSign,cRLSign',
                                    '-keyout', str(key), '-out', str(cert)],
                                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                os.chmod(key, 0o600)
        return cert, key

    def issue_folder_certificate(self, csr):
        if not isinstance(csr, str) or 'BEGIN CERTIFICATE REQUEST' not in csr or len(csr) > MAX_CSR:
            raise ValueError('Invalid certificate request')
        ca_cert, ca_key = self.folder_ca()
        # Serialized: openssl -CAcreateserial reads and rewrites the .srl file,
        # so concurrent issuances must not race each other on it.
        with self.folder_lock:
            with tempfile.TemporaryDirectory() as workspace:
                request = Path(workspace) / 'request.csr'
                issued = Path(workspace) / 'issued.crt'
                request.write_text(csr)
                subprocess.run(['openssl', 'x509', '-req', '-in', str(request), '-CA', str(ca_cert),
                                '-CAkey', str(ca_key), '-days', '825', '-sha256', '-CAcreateserial',
                                '-out', str(issued)],
                               check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                pem = issued.read_text()
        der = ssl.PEM_cert_to_DER_cert(pem)
        return pem, hashlib.sha256(der).hexdigest()

    def record_folder_event(self, name):
        # One JSON object per line; the menu bar app tails this file to learn about new
        # recordings within seconds instead of waiting for its next poll of the phone.
        # Read-modify-write under a lock with an atomic replace, so a reader never sees a
        # half-written line and concurrent notifications cannot interleave or lose lines.
        event = {'t': time.time(), 'type': 'folder-update', 'name': name}
        temporary = None
        with self.events_lock:
            try:
                lines = []
                if self.folder_events.exists():
                    lines = [line for line in self.folder_events.read_text().splitlines() if line.strip()]
                lines.append(json.dumps(event, ensure_ascii=False))
                lines = lines[-MAX_EVENTS:]
                temporary = self.state / ('.folder-events-' + secrets.token_hex(8))
                with self._restrictive_umask():
                    temporary.write_text('\n'.join(lines) + '\n')
                os.chmod(temporary, 0o600)
                os.replace(temporary, self.folder_events)
            finally:
                if temporary is not None:
                    temporary.unlink(missing_ok=True)

    def note_authenticated_peer(self, device, host):
        # Address discovery fallback for paired phones when multicast is unavailable.
        # No bearer token is written; the Mac still pins the saved phone certificate.
        try:
            address = ipaddress.ip_address(host)
        except ValueError:
            return
        if address.is_loopback or address.is_unspecified:
            return
        if not (address.is_private or address in TAILNET_IPV4):
            return
        now = time.time()
        with self.peers_lock:
            previous = self.active_peers.get(device)
            if previous and previous['host'] == host and 0 <= now - previous['seen'] < 5:
                return
            self.active_peers = {key: value for key, value in self.active_peers.items() if 0 <= now - value['seen'] < 120}
            self.active_peers[device] = {'device': device, 'host': host, 'seen': now}
            values = sorted(self.active_peers.values(), key=lambda value: value['seen'], reverse=True)[:32]
            temporary = self.state / ('.active-peers-' + secrets.token_hex(8))
            try:
                with open(temporary, 'x', opener=lambda path, flags: os.open(path, flags, 0o600)) as output:
                    json.dump(values, output)
                os.replace(temporary, self.state / 'active-peers.json')
                self.notify_parent(b"a")
            finally:
                temporary.unlink(missing_ok=True)

    @staticmethod
    @contextlib.contextmanager
    def _restrictive_umask():
        # Keys land on disk with the default umask otherwise (0644 until the explicit chmod).
        previous = os.umask(0o077)
        try:
            yield
        finally:
            os.umask(previous)


class Handler(BaseHTTPRequestHandler):
    server_version = 'FileWeave/1'
    protocol_version = 'HTTP/1.1'

    def setup(self):
        super().setup()
        self.connection.settimeout(60)

    def log_message(self, *args):
        pass  # Never log file names, clipboard text, pairing tokens or Authorization headers.

    def json(self, status, value):
        data = json.dumps(value, ensure_ascii=False).encode('utf-8')
        self.send_response(status)
        self.send_header('Content-Type', 'application/json; charset=utf-8')
        self.send_header('Content-Length', str(len(data)))
        self.send_header('Cache-Control', 'no-store')
        self.send_header('X-Content-Type-Options', 'nosniff')
        self.end_headers()
        self.wfile.write(data)

    def bearer(self):
        credential = self.headers.get('Authorization', '')
        return credential[7:] if credential.startswith('Bearer ') else ''

    def authorized(self):
        token = self.bearer()
        if not re.fullmatch(r'[A-Za-z0-9_-]{40,128}', token) or not (hmac.compare_digest(token, self.server.token) or self.server.pairings.authorized(token)):
            self.close_connection = True
            self.json(401, {'error': 'Pairing required'})
            return False
        if not hmac.compare_digest(token, self.server.token):
            self.server.note_authenticated_peer(hashlib.sha256(token.encode()).hexdigest(), self.client_address[0])
        return True

    def endpoint(self):
        url = urlsplit(self.path)
        return url.path, parse_qs(url.query)

    @staticmethod
    def safe_name(query):
        name = query.get('name', [''])[0]
        if not name or name in ('.', '..') or '/' in name or '\\' in name or '\x00' in name or name.startswith('.') or len(name.encode('utf-8')) > 240:
            raise ValueError('Invalid file name')
        return name

    def do_GET(self):
        if not self.authorized():
            return
        try:
            endpoint, query = self.endpoint()
            if endpoint == '/v1/status':
                self.json(200, self.server.status())
            elif endpoint == '/v1/highlight':
                identifier = query.get('id', [''])[0]
                if not re.fullmatch(r'[a-f0-9]{32}', identifier):
                    self.json(400, {'error': 'Invalid highlight request'})
                    return
                device = hashlib.sha256(self.bearer().encode()).hexdigest()
                try:
                    receipt = json.loads((self.server.state / 'highlight-ack.json').read_text())
                    shown = (receipt.get('id') == identifier and receipt.get('device') == device
                             and 0 <= time.time() - receipt['time'] < 120)
                except (AttributeError, KeyError, TypeError, ValueError, OSError):
                    shown = False
                self.json(200, {'state': 'shown' if shown else 'pending'})
            elif endpoint == '/v1/files':
                files = [{'name': f.name, 'size': f.stat().st_size} for f in self.server.shared.iterdir()
                         if not f.name.startswith('.') and f.is_file() and not f.is_symlink()]
                self.json(200, {'files': sorted(files, key=lambda f: f['name'].casefold())})
            elif endpoint == '/v1/file':
                name = self.safe_name(query)
                file = self.server.shared / name
                if file.is_symlink() or not file.is_file():
                    self.json(404, {'error': 'File unavailable'})
                    return
                with file.open('rb') as source:
                    size = os.fstat(source.fileno()).st_size
                    start, end, status = 0, size - 1, 200
                    if self.headers.get('Range'):
                        match = re.fullmatch(r'bytes=(\d+)-(\d*)', self.headers['Range'])
                        if not match:
                            self.json(416, {'error': 'Unsupported range'})
                            return
                        start = int(match[1])
                        end = min(int(match[2]) if match[2] else end, end)
                        if start > end or start >= size:
                            self.json(416, {'error': 'Range exceeds file'})
                            return
                        status = 206
                    self.send_response(status)
                    self.send_header('Content-Type', 'application/octet-stream')
                    self.send_header('Accept-Ranges', 'bytes')
                    self.send_header('Content-Length', str(max(0, end-start+1)))
                    self.send_header('Cache-Control', 'no-store')
                    if status == 206:
                        self.send_header('Content-Range', f'bytes {start}-{end}/{size}')
                    self.end_headers()
                    source.seek(start)
                    remaining = end-start+1
                    while remaining > 0:
                        data = source.read(min(remaining, 128*1024))
                        if not data:
                            break
                        self.wfile.write(data)
                        remaining -= len(data)
            elif endpoint == '/v1/received-clipboard':
                with self.server.clipboard_lock:
                    value = self.server.received_clipboard
                    values = list(self.server.received_clipboards)
                self.json(200, {'clipboard': value, 'clipboards': values})
            elif endpoint == '/v1/clipboard':
                with self.server.clipboard_lock:
                    value = self.server.clipboard.read()
                if len(value.encode('utf-8')) > MAX_TEXT:
                    self.json(413, {'error': 'Clipboard text is too large'})
                else:
                    self.json(200, {'text': value})
            else:
                self.json(404, {'error': 'Unknown endpoint'})
        except (ValueError, OSError):
            self.close_connection = True
            self.json(400, {'error': 'Request failed'})

    def body(self, limit):
        total = 0
        transfer = self.headers.get('Transfer-Encoding', '').lower()
        if transfer and transfer != 'chunked':
            raise ValueError('Unsupported transfer encoding')
        if transfer == 'chunked':
            while True:
                line = self.rfile.readline(128)
                if len(line) >= 128 or not line.endswith(b'\r\n'):
                    raise ValueError('Malformed chunk')
                size = int(line.strip().split(b';')[0], 16)
                if size < 0 or total + size > limit:
                    raise ValueError('Body exceeds limit')
                if size == 0:
                    if self.rfile.readline(128) != b'\r\n':
                        raise ValueError('Trailers unsupported')
                    return
                remaining = size
                while remaining:
                    data = self.rfile.read(min(remaining, 128*1024))
                    if not data:
                        raise ValueError('Truncated body')
                    total += len(data)
                    remaining -= len(data)
                    yield data
                if self.rfile.read(2) != b'\r\n':
                    raise ValueError('Malformed chunk terminator')
        else:
            remaining = int(self.headers.get('Content-Length', '-1'))
            if remaining < 0 or remaining > limit:
                raise ValueError('Invalid body length')
            while remaining:
                data = self.rfile.read(min(remaining, 128*1024))
                if not data:
                    raise ValueError('Truncated body')
                remaining -= len(data)
                yield data

    def do_POST(self):
        endpoint, _ = self.endpoint()
        if endpoint in ('/v1/pair/start', '/v1/pair/poll', '/v1/pair/cancel'):
            try:
                value = json.loads(b''.join(self.body(2048)))
                if endpoint.endswith('/start'):
                    status, result = self.server.pairings.start(value['nonce'], value['name'], self.client_address[0])
                elif endpoint.endswith('/cancel'):
                    status, result = self.server.pairings.cancel(value['id'], value['nonce'])
                else:
                    status, result = self.server.pairings.poll(value['id'], value['nonce'])
                self.json(status, result)
            except (ValueError, KeyError, TypeError, OSError, UnicodeError):
                self.close_connection = True
                self.json(400, {'error': 'Invalid pairing request'})
            return
        if endpoint == '/v1/folder-key':
            token = self.bearer()
            if not self.authorized():
                return
            if hmac.compare_digest(token, self.server.token):
                self.close_connection = True
                self.json(403, {'error': 'Device pairing required'})
                return
            try:
                value = json.loads(b''.join(self.body(MAX_CSR)))
                pem, fingerprint = self.server.issue_folder_certificate(value['csr'])
                if not self.server.pairings.record_folder_key(token, fingerprint):
                    raise ValueError('Unknown paired device')
                self.json(200, {'cert': pem, 'fp': fingerprint})
            except (ValueError, KeyError, TypeError, OSError, subprocess.SubprocessError):
                self.close_connection = True
                self.json(400, {'error': 'Certificate request failed'})
            return
        if not self.authorized():
            return
        temporary = None
        transfer_name = None
        try:
            endpoint, query = self.endpoint()
            if endpoint == '/v1/clipboard':
                data = b''.join(self.body(MAX_TEXT))
                value = json.loads(data)['text']
                if not isinstance(value, str) or len(value.encode('utf-8')) > MAX_TEXT:
                    raise ValueError('Invalid clipboard text')
                with self.server.clipboard_lock:
                    self.server.clipboard.write(value)
                    # Foreground auto-sync and an explicit send can arrive together.
                    # Coalesce only consecutive identical content, under the same lock;
                    # preserve its ID/name and still restore the Mac pasteboard above.
                    latest = self.server.received_clipboard
                    if latest is None or latest['text'] != value:
                        item = {'id': secrets.token_hex(16), 'time': time.time(), 'text': value}
                        self.server.received_clipboard = item
                        self.server.received_clipboards.insert(0, item)
                        del self.server.received_clipboards[50:]
                self.json(200, {'ok': True})
            elif endpoint == '/v1/file':
                name = self.safe_name(query)
                transfer_name = name
                temporary = self.server.downloads / ('.fileweave-incoming-' + secrets.token_hex(16))
                with temporary.open('xb') as dest:
                    for data in self.body(MAX_FILE):
                        dest.write(data)
                    dest.flush()
                    os.fsync(dest.fileno())
                # Hard-link atomically, never overwrite an existing received file (or a symlink).
                while True:
                    target = self.server.unique_download_target(name)
                    try:
                        os.link(temporary, target)
                        break
                    except FileExistsError:
                        continue
                try:
                    self.server.record_transfer(target.name, target)
                except OSError:
                    # Once linked, a transfer is saved even if its optional history could not be recorded.
                    pass
                self.json(201, {'name': target.name, 'ok': True})
            elif endpoint == '/v1/highlight':
                json.loads(b''.join(self.body(MAX_EVENT_BODY)))
                event = {'id': secrets.token_hex(16), 'time': time.time(),
                         'device': hashlib.sha256(self.bearer().encode()).hexdigest()}
                with self.server.events_lock:
                    temporary = self.server.state / ('.highlight-' + secrets.token_hex(8))
                    with open(temporary, 'x', encoding='utf-8') as dest:
                        os.chmod(temporary, 0o600)
                        json.dump(event, dest)
                    os.replace(temporary, self.server.state / 'highlight.json')
                self.server.notify_parent(b"h")
                self.json(200, {'ok': True, 'id': event['id']})
            elif endpoint == '/v1/notify':
                value = json.loads(b''.join(self.body(MAX_EVENT_BODY)))
                if not isinstance(value, dict) or value.get('type') != 'folder-update':
                    raise ValueError('Unknown event type')
                name = value['name']
                if not isinstance(name, str) or not name or '/' in name or '\\' in name \
                        or '\x00' in name or name.startswith('.') or len(name.encode('utf-8')) > 240:
                    raise ValueError('Invalid file name')
                self.server.record_folder_event(name)
                self.json(200, {'ok': True})
            else:
                self.close_connection = True
                self.json(404, {'error': 'Unknown endpoint'})
        except (ValueError, KeyError, OSError, UnicodeError):
            if transfer_name is not None:
                try:
                    self.server.record_transfer(transfer_name, status='failed')
                except OSError:
                    pass
            self.close_connection = True
            self.json(400, {'error': 'Request failed or body exceeds limit'})
        finally:
            if temporary is not None:
                temporary.unlink(missing_ok=True)

    def do_PATCH(self):
        if not self.authorized():
            return
        try:
            endpoint, _ = self.endpoint()
            if endpoint != '/v1/received-clipboard':
                self.json(404, {'error': 'Unknown endpoint'})
                return
            value = json.loads(b''.join(self.body(MAX_EVENT_BODY)))
            item_id, name = value['id'], value['name']
            if not isinstance(item_id, str) or not re.fullmatch(r'[0-9a-f]{32}', item_id):
                raise ValueError('Invalid clipboard id')
            if not isinstance(name, str) or len(name.encode('utf-8')) > 240:
                raise ValueError('Invalid clipboard name')
            name = name.strip()
            with self.server.clipboard_lock:
                item = next((item for item in self.server.received_clipboards if item['id'] == item_id), None)
                if item is None:
                    self.json(404, {'error': 'Clipboard item unavailable'})
                    return
                if name:
                    item['name'] = name
                else:
                    item.pop('name', None)
                result = dict(item)
            self.json(200, {'clipboard': result})
        except (ValueError, KeyError, TypeError, UnicodeError):
            self.close_connection = True
            self.json(400, {'error': 'Invalid clipboard update'})

    def do_DELETE(self):
        if not self.authorized():
            return
        try:
            endpoint, query = self.endpoint()
            if endpoint != '/v1/received-clipboard':
                self.json(404, {'error': 'Unknown endpoint'})
                return
            item_id = query.get('id', [None])[0]
            if item_id is not None and not re.fullmatch(r'[0-9a-f]{32}', item_id):
                raise ValueError('Invalid clipboard id')
            with self.server.clipboard_lock:
                before = len(self.server.received_clipboards)
                if item_id is None:
                    self.server.received_clipboards.clear()
                else:
                    self.server.received_clipboards[:] = [
                        item for item in self.server.received_clipboards if item['id'] != item_id
                    ]
                self.server.received_clipboard = (
                    self.server.received_clipboards[0] if self.server.received_clipboards else None
                )
                deleted = before - len(self.server.received_clipboards)
            self.json(200, {'ok': True, 'deleted': deleted})
        except (ValueError, UnicodeError):
            self.close_connection = True
            self.json(400, {'error': 'Invalid clipboard deletion'})


def lan_ip():
    # A VPN may own the default route and return a synthetic address unreachable by the phone.
    if sys.platform == 'darwin':
        for index in range(10):
            try:
                result = subprocess.run(['/usr/sbin/ipconfig', 'getifaddr', f'en{index}'],
                                        capture_output=True, text=True, timeout=1)
                value = result.stdout.strip()
                address = ipaddress.ip_address(value)
                if not address.is_loopback and not address.is_link_local:
                    return value
            except (OSError, ValueError, subprocess.TimeoutExpired):
                continue
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(('192.0.2.1', 9))
            return s.getsockname()[0]
    except OSError:
        return '127.0.0.1'


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--state', type=Path, default=Path(__file__).parent / '.state')
    parser.add_argument('--downloads', type=Path, default=Path.home() / 'Downloads')
    parser.add_argument('--port', type=int, default=8787)
    parser.add_argument('--notify-parent', action='store_true', help=argparse.SUPPRESS)
    args = parser.parse_args()

    def notify(event):
        # Each byte is atomic across HTTP threads. State and credentials stay in the private directory.
        try:
            os.write(sys.stdout.fileno(), event)
        except BrokenPipeError:
            pass

    bridge = Bridge(('0.0.0.0', args.port), args.state, downloads=args.downloads,
                    notify_parent=notify if args.notify_parent else None)
    host = lan_ip()
    info = {'uri': bridge.pairing(host), 'host': host, 'port': bridge.server_port, 'pin': bridge.pin}
    bridge.pairings._write(args.state / 'pairing.json', info)
    print(f'FileWeave Mac bridge running on HTTPS port {bridge.server_port}. Pairing is available in the menu bar.',
          file=sys.stderr if args.notify_parent else sys.stdout, flush=True)
    bridge.notify_parent(b"r")
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(bridge, selectors.EVENT_READ)
            if args.notify_parent:
                selector.register(sys.stdin, selectors.EVENT_READ)
            next_announcement = time.monotonic()
            while True:
                if next_announcement is not None and time.monotonic() >= next_announcement:
                    delay = bridge.tailnet.announce(bridge.server_port, bridge.pin)
                    next_announcement = None if delay is None else time.monotonic() + delay
                timeout = None if next_announcement is None else max(0, next_announcement - time.monotonic())
                for key, _ in selector.select(timeout):
                    if key.fileobj is sys.stdin:
                        return
                    bridge.handle_request()
    finally:
        bridge.server_close()


if __name__ == '__main__':
    main()
