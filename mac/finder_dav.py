"""Read-only WebDAV for Finder, backed by the paired phone's HTTPS storage API."""

import base64
import hashlib
import hmac
import http.client
import json
import mimetypes
import re
import shutil
import ssl
import sys
import threading
import time
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import quote, unquote, urlencode, urlsplit
from xml.etree import ElementTree as ET


DAV = '{DAV:}'
ET.register_namespace('D', 'DAV:')
MAX_LIST_BYTES = 8 * 1024 * 1024
LISTING_CACHE_SECONDS = 2
LISTING_CACHE_ENTRIES = 64


def valid_segment(value):
    return (isinstance(value, str) and value not in ('', '.', '..')
            and '/' not in value and '\\' not in value
            and all(ord(char) >= 32 and ord(char) != 127 for char in value))


class UpstreamError(Exception):
    def __init__(self, status):
        self.status = status


class PhoneStorage:
    def __init__(self, host, port, pin, token, peers_file):
        self.host = host
        self.port = port
        self.pin = bytes.fromhex(pin)
        self.device = hashlib.sha256(token.encode()).hexdigest()
        self.peers_file = Path(peers_file)
        self.authorization = 'Bearer ' + token
        self.context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        self.context.minimum_version = ssl.TLSVersion.TLSv1_2
        self.context.check_hostname = False
        self.context.verify_mode = ssl.CERT_NONE
        self.listings = {}
        self.listings_lock = threading.Lock()

    def current_host(self):
        # The same mount stays open across Wi-Fi/VPN changes. The bridge publishes
        # the source of each paired device's authenticated heartbeat atomically.
        try:
            now = time.time()
            for peer in json.loads(self.peers_file.read_bytes()):
                if peer['device'] == self.device and 0 <= now - peer['seen'] < 120:
                    return peer['host']
        except (OSError, KeyError, ValueError, TypeError):
            pass
        return self.host

    def connect(self):
        for host in dict.fromkeys((self.current_host(), self.host)):
            # If a new heartbeat uses a network on which the phone's file port
            # is blocked, promptly try the route that originally mounted it.
            timeout = 12 if host == self.host else 8
            connection = http.client.HTTPSConnection(host, self.port, timeout=timeout, context=self.context)
            try:
                connection.connect()
                cert = connection.sock.getpeercert(binary_form=True)
                if not hmac.compare_digest(hashlib.sha256(cert).digest(), self.pin):
                    raise UpstreamError(502)
                connection.sock.settimeout(12)
                return connection
            except (OSError, http.client.HTTPException, UpstreamError):
                connection.close()
                if host == self.host:
                    raise

    @contextmanager
    def request(self, method, endpoint, path, byte_range=None):
        connection = self.connect()
        try:
            headers = {'Authorization': self.authorization}
            if byte_range is not None:
                headers['Range'] = byte_range
            # The paired API decodes percent escapes and treats '+' literally. The mount
            # endpoint intentionally exposes the actual phone-storage root directly.
            query = urlencode({'path': '/'.join(path), 'selected': '0', 'mount': '1'}, quote_via=quote)
            connection.request(method, endpoint + '?' + query, headers=headers)
            yield connection.getresponse()
        finally:
            connection.close()

    def list(self, path):
        # webdavfs stats every entry right after listing a folder, one PROPFIND per
        # item. Each of those would otherwise re-list the parent directory over a
        # fresh TLS connection, which is what made Finder show "Loading" for seconds.
        key = tuple(path)
        now = time.monotonic()
        with self.listings_lock:
            cached = self.listings.get(key)
            if cached and cached[0] > now:
                return cached[1]
        listing = self.fetch_listing(key)
        with self.listings_lock:
            self.listings = {name: value for name, value in self.listings.items() if value[0] > now}
            if len(self.listings) >= LISTING_CACHE_ENTRIES:
                del self.listings[min(self.listings, key=lambda name: self.listings[name][0])]
            self.listings[key] = (now + LISTING_CACHE_SECONDS, listing)
        return listing

    def fetch_listing(self, path):
        with self.request('GET', '/v1/storage', path) as response:
            if response.status != 200:
                raise UpstreamError(404 if response.status in (403, 404) else 502)
            payload = response.read(MAX_LIST_BYTES + 1)
        if len(payload) > MAX_LIST_BYTES:
            raise UpstreamError(507)
        listing = json.loads(payload)
        if not listing['enabled']:
            raise UpstreamError(403)
        return {entry['name']: entry for entry in listing['items'] if valid_segment(entry.get('name'))}

    def file(self, method, path, byte_range):
        return self.request(method, '/v1/storage/file', path, byte_range)


class DAVServer(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 8

    def __init__(self, storage, volume, password):
        self.storage = storage
        self.volume = volume
        self.authorization = 'Basic ' + base64.b64encode(('fileweave:' + password).encode()).decode()
        self.slots = threading.BoundedSemaphore(8)
        super().__init__(('127.0.0.1', 0), Handler)

    def process_request(self, request, client_address):
        if not self.slots.acquire(blocking=False):
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except BaseException:
            self.slots.release()
            raise

    def process_request_thread(self, request, address):
        try:
            super().process_request_thread(request, address)
        finally:
            self.slots.release()


class Handler(BaseHTTPRequestHandler):
    server_version = 'FileWeaveDAV/1'

    def setup(self):
        super().setup()
        self.connection.settimeout(15)

    def log_message(self, *_):
        pass

    def reply(self, status, body=b'', headers=()):
        self.send_response(status)
        self.send_header('DAV', '1')
        self.send_header('Content-Length', str(len(body)))
        for key, value in headers:
            self.send_header(key, value)
        self.end_headers()
        if body and self.command != 'HEAD':
            self.wfile.write(body)

    def path_parts(self):
        target = urlsplit(self.path)
        if target.netloc or target.scheme or target.query or target.fragment or not target.path.startswith('/'):
            raise UpstreamError(400)
        raw = target.path.rstrip('/').split('/')[1:]
        parts = [unquote(part, errors='strict') for part in raw]
        if not all(map(valid_segment, parts)):
            raise UpstreamError(400)
        # The Finder URL mounts the DAV server root directly.  The device name is
        # metadata for the volume, never a virtual directory in phone storage.
        return parts

    def authenticate(self):
        value = self.headers.get('Authorization', '')
        if not hmac.compare_digest(value.encode(), self.server.authorization.encode()):
            self.reply(401, headers=(('WWW-Authenticate', 'Basic realm="FileWeave"'),))
            return False
        return True

    def do_OPTIONS(self):
        self.reply(200, headers=(('Allow', 'OPTIONS, PROPFIND, GET, HEAD'), ('MS-Author-Via', 'DAV')))

    def stat(self, path):
        if not path:
            return {'directory': True, 'size': 0, 'name': self.server.volume}
        try:
            return self.server.storage.list(path[:-1])[path[-1]]
        except KeyError as error:
            raise UpstreamError(404) from error

    def append_properties(self, parent, path, entry):
        result = ET.SubElement(parent, DAV + 'response')
        href = '/' if not path else '/' + '/'.join(quote(part, safe='') for part in path)
        ET.SubElement(result, DAV + 'href').text = href + ('/' if path and entry['directory'] else '')
        success = ET.SubElement(result, DAV + 'propstat')
        properties = ET.SubElement(success, DAV + 'prop')
        ET.SubElement(properties, DAV + 'displayname').text = entry['name']
        resource_type = ET.SubElement(properties, DAV + 'resourcetype')
        if entry['directory']:
            ET.SubElement(resource_type, DAV + 'collection')
        else:
            ET.SubElement(properties, DAV + 'getcontentlength').text = str(entry['size'])
            content_type = mimetypes.guess_type(entry['name'])[0] or 'application/octet-stream'
            ET.SubElement(properties, DAV + 'getcontenttype').text = content_type
        if entry.get('modified', 0) > 0:
            from email.utils import formatdate
            ET.SubElement(properties, DAV + 'getlastmodified').text = formatdate(entry['modified'] / 1000, usegmt=True)
        ET.SubElement(success, DAV + 'status').text = 'HTTP/1.1 200 OK'

    def do_PROPFIND(self):
        if not self.authenticate():
            return
        depth = self.headers.get('Depth', '0')
        if depth not in ('0', '1'):
            self.reply(403)
            return
        try:
            path = self.path_parts()
            entry = self.stat(path)
            children = self.server.storage.list(path) if entry['directory'] and (depth == '1' or not path) else {}
            result = ET.Element(DAV + 'multistatus')
            self.append_properties(result, path, entry)
            if depth == '1':
                for name, child in children.items():
                    self.append_properties(result, [*path, name], child)
            self.reply(207, ET.tostring(result, encoding='utf-8', xml_declaration=True),
                       headers=(('Content-Type', 'application/xml; charset=utf-8'),))
        except UpstreamError as error:
            self.reply(error.status)
        except (ValueError, KeyError, OSError, http.client.HTTPException):
            self.reply(503)

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        if not self.authenticate():
            return
        sent = False
        try:
            path = self.path_parts()
            if not path:
                self.server.storage.list(path)
                self.reply(200)
                return
            byte_range = self.headers.get('Range')
            if byte_range is not None and not re.fullmatch(r'bytes=(?:[0-9]+-[0-9]*|-[0-9]+)', byte_range):
                self.reply(416)
                return
            with self.server.storage.file(self.command, path, byte_range) as origin:
                if origin.status not in (200, 206):
                    self.reply(origin.status if origin.status in (403, 404, 416) else 502)
                    return
                if origin.getheader('Content-Type') != 'application/octet-stream':
                    self.reply(404)
                    return
                self.send_response(origin.status)
                for header in ('Content-Length', 'Content-Range', 'Accept-Ranges'):
                    if value := origin.getheader(header):
                        self.send_header(header, value)
                self.send_header('Content-Type', mimetypes.guess_type(path[-1])[0] or 'application/octet-stream')
                self.end_headers()
                sent = True
                if self.command == 'GET':
                    shutil.copyfileobj(origin, self.wfile, length=128 * 1024)
        except (ValueError, KeyError, OSError, http.client.HTTPException, UpstreamError):
            if not sent:
                self.reply(503)

    def do_PUT(self):
        self.reply(405)

    do_DELETE = do_MKCOL = do_MOVE = do_COPY = do_LOCK = do_UNLOCK = do_PROPPATCH = do_PUT


def main():
    config = json.loads(sys.stdin.readline(4096))
    volume = config['volume']
    if not valid_segment(volume):
        raise ValueError('Invalid volume name')
    phone = PhoneStorage(config['host'], config['port'], config['pin'], config['token'], config['peersFile'])
    phone.list([])
    with DAVServer(phone, volume, config['password']) as server:
        print(server.server_port, flush=True)
        def parent_monitor():
            sys.stdin.buffer.read()
            server.shutdown()
        threading.Thread(target=parent_monitor, daemon=True).start()
        server.serve_forever()


if __name__ == '__main__':
    try:
        main()
    except (UpstreamError, OSError, ValueError, KeyError, http.client.HTTPException):
        sys.exit(1)
