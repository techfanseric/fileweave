import http.client
import hashlib
import json
from pathlib import Path
import ssl
import tempfile
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from unittest.mock import patch
from bridge import Bridge


class MemoryClipboard:
    def __init__(self): self.value = ''
    def read(self): return self.value
    def write(self, value): self.value = value


class BridgeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.server = Bridge(('127.0.0.1', 0), cls.temp.name, MemoryClipboard(), Path(cls.temp.name) / 'Downloads')
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()
        cls.context = ssl.create_default_context(cafile=str(cls.server.cert))
        (cls.server.shared / 'sample.mp4').write_bytes(bytes(range(256)) * 20)

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown(); cls.server.server_close(); cls.thread.join(); cls.temp.cleanup()

    def request(self, method, path, body=None, headers=None, authorized=True, chunked=False):
        conn = http.client.HTTPSConnection('localhost', self.server.server_port, context=self.context)
        h = {'Authorization': 'Bearer ' + self.server.token} if authorized else {}
        h.update(headers or {})
        conn.request(method, path, body, h, encode_chunked=chunked)
        response = conn.getresponse()
        status, result = response.status, response.read()
        conn.close()
        return status, result

    def test_highlight_requires_pairing_and_contains_no_bearer(self):
        self.assertEqual(self.request('POST', '/v1/highlight', b'{}', authorized=False)[0], 401)
        self.assertEqual(self.request('POST', '/v1/highlight', b'{}')[0], 200)
        event = json.loads((self.server.state / 'highlight.json').read_text())
        self.assertEqual(len(event['device']), 64)
        self.assertNotIn(self.server.token, json.dumps(event))
        first = event['id']
        self.assertEqual(self.request('POST', '/v1/highlight', b'{}')[0], 200)
        self.assertNotEqual(first, json.loads((self.server.state / 'highlight.json').read_text())['id'])

    def test_requires_pairing(self):
        self.assertEqual(self.request('GET', '/v1/status', authorized=False)[0], 401)
        self.assertEqual(self.request('POST', '/v1/clipboard', b'{}', authorized=False)[0], 401)

    def test_authenticated_status_returns_online_tailnet_address(self):
        with patch.object(self.server.tailnet, 'host', return_value='100.82.10.1') as lookup:
            self.assertEqual(self.request('GET', '/v1/status', authorized=False)[0], 401)
            lookup.assert_not_called()
            status, body = self.request('GET', '/v1/status')
            self.assertEqual(status, 200)
            self.assertEqual(json.loads(body)['tailnetHost'], '100.82.10.1')
            lookup.return_value = None
            self.assertNotIn('tailnetHost', json.loads(self.request('GET', '/v1/status')[1]))

    def test_range_playback(self):
        status, result = self.request('GET', '/v1/file?name=sample.mp4', headers={'Range': 'bytes=250-270'})
        self.assertEqual(status, 206)
        self.assertEqual(result, (bytes(range(256))*20)[250:271])
        self.assertEqual(self.request('GET', '/v1/file?name=sample.mp4', headers={'Range': 'bytes=99999-'})[0], 416)

    def test_traversal_and_symlink(self):
        for name in ['../credentials.json', '%2Fetc%2Fpasswd', '..', '.hidden']:
            self.assertEqual(self.request('GET', '/v1/file?name='+name)[0], 400)
        link = self.server.shared / 'secret-link'
        link.symlink_to(self.server.state/'credentials.json')
        self.assertEqual(self.request('GET', '/v1/file?name=secret-link')[0], 404)
        link.unlink()

    def test_upload_chunked_and_collision(self):
        self.assertEqual(self.request('POST', '/v1/file?name=hello.txt', [b'hello', b' world'], chunked=True)[0], 201)
        self.assertEqual((self.server.downloads/'hello.txt').read_bytes(), b'hello world')
        status, data = self.request('POST', '/v1/file?name=hello.txt', b'second')
        self.assertEqual(status, 201)
        self.assertNotEqual(json.loads(data)['name'], 'hello.txt')
        self.assertEqual((self.server.downloads/'hello.txt').read_bytes(), b'hello world')
        self.assertFalse(list(self.server.downloads.glob('.fileweave-incoming-*')))
        events = [json.loads(line) for line in self.server.transfer_history.read_text().splitlines()]
        self.assertEqual(events[-1]['path'], str(self.server.downloads / json.loads(data)['name']))

    def test_legacy_inbox_migrates_to_downloads_without_losing_hidden_files(self):
        with tempfile.TemporaryDirectory() as root:
            state = Path(root) / 'state'
            legacy = state / 'inbox'
            downloads = Path(root) / 'Downloads'
            legacy.mkdir(parents=True)
            (legacy / 'report.txt').write_text('old copy')
            (legacy / '.notes').write_text('hidden copy')
            (legacy / '.incoming-interrupted').write_text('unfinished')
            downloads.mkdir()
            (downloads / 'report.txt').write_text('existing')

            server = Bridge(('127.0.0.1', 0), state, MemoryClipboard(), downloads)
            server.server_close()

            self.assertEqual((downloads / 'report.txt').read_text(), 'existing')
            self.assertEqual((downloads / 'report 2.txt').read_text(), 'old copy')
            self.assertEqual((downloads / '.notes').read_text(), 'hidden copy')
            self.assertEqual((legacy / '.incoming-interrupted').read_text(), 'unfinished')
            events = [json.loads(line) for line in (state / 'transfer-history.jsonl').read_text().splitlines()]
            self.assertEqual({event['name'] for event in events}, {'report 2.txt', '.notes'})

    def test_clipboard_unicode(self):
        text = 'FileWeave 中文 🧵'
        self.assertEqual(self.request('POST', '/v1/clipboard', json.dumps({'text': text}).encode())[0], 200)
        self.assertEqual(json.loads(self.request('GET', '/v1/clipboard')[1])['text'], text)

    def test_clipboard_auto_sync_and_manual_send_share_one_history_entry(self):
        self.request('DELETE', '/v1/received-clipboard')
        payload = json.dumps({'text': 'same phone copy 中文'}).encode()
        with ThreadPoolExecutor(max_workers=2) as pool:
            replies = list(pool.map(lambda _: self.request('POST', '/v1/clipboard', payload)[0], range(2)))
        self.assertEqual(replies, [200, 200])
        snapshot = lambda: json.loads(self.request('GET', '/v1/received-clipboard')[1])
        first = snapshot()['clipboard']
        self.assertEqual(snapshot()['clipboards'], [first])
        self.request('PATCH', '/v1/received-clipboard', json.dumps({'id': first['id'], 'name': 'Saved name'}).encode())
        renamed = snapshot()['clipboard']
        self.server.clipboard.write('different Mac content')
        self.assertEqual(self.request('POST', '/v1/clipboard', payload)[0], 200)
        self.assertEqual(snapshot()['clipboards'], [renamed])
        self.assertEqual(self.server.clipboard.read(), first['text'])
        self.assertEqual(renamed['name'], 'Saved name')

        self.request('POST', '/v1/clipboard', json.dumps({'text': 'intervening copy'}).encode())
        self.request('POST', '/v1/clipboard', payload)
        entries = snapshot()['clipboards']
        self.assertEqual(len(entries), 3)
        self.assertNotEqual(entries[0]['id'], first['id'])
        self.assertEqual(entries[0]['text'], first['text'])
        self.request('DELETE', '/v1/received-clipboard')
        self.request('POST', '/v1/clipboard', payload)
        self.assertEqual(len(snapshot()['clipboards']), 1)
        self.assertNotEqual(snapshot()['clipboard']['id'], entries[0]['id'])

    def test_latest_received_clipboard_is_memory_only_and_not_the_mac_clipboard(self):
        self.assertEqual(self.request('DELETE', '/v1/received-clipboard')[0], 200)
        text = 'phone test clipboard 中文'
        self.assertEqual(self.request('POST', '/v1/clipboard', json.dumps({'text': text}).encode())[0], 200)
        response = json.loads(self.request('GET', '/v1/received-clipboard')[1])
        first = response['clipboard']
        self.assertEqual(response['clipboards'], [first])
        self.assertEqual(first['text'], text)
        self.server.clipboard.write('later Mac copy')
        self.assertEqual(json.loads(self.request('GET', '/v1/received-clipboard')[1])['clipboard'], first)
        self.request('POST', '/v1/clipboard', json.dumps({'text': 'next phone copy'}).encode())
        response = json.loads(self.request('GET', '/v1/received-clipboard')[1])
        second = response['clipboard']
        self.assertNotEqual(first['id'], second['id'])
        self.assertEqual(second['text'], 'next phone copy')
        self.assertEqual([item['id'] for item in response['clipboards']], [second['id'], first['id']])

        rename = json.dumps({'id': first['id'], 'name': 'Reference text'}).encode()
        self.assertEqual(self.request('PATCH', '/v1/received-clipboard', rename)[0], 200)
        renamed = json.loads(self.request('GET', '/v1/received-clipboard')[1])['clipboards'][1]
        self.assertEqual(renamed['name'], 'Reference text')
        self.assertEqual(renamed['text'], text)

        self.assertEqual(self.request('DELETE', '/v1/received-clipboard?id=' + first['id'])[0], 200)
        remaining = json.loads(self.request('GET', '/v1/received-clipboard')[1])
        self.assertEqual([item['id'] for item in remaining['clipboards']], [second['id']])
        self.assertEqual(remaining['clipboard']['id'], second['id'])
        self.assertEqual(self.request('DELETE', '/v1/received-clipboard')[0], 200)
        cleared = json.loads(self.request('GET', '/v1/received-clipboard')[1])
        self.assertIsNone(cleared['clipboard'])
        self.assertEqual(cleared['clipboards'], [])
        self.assertEqual(self.request('GET', '/v1/received-clipboard', authorized=False)[0], 401)
        self.assertEqual(self.request('DELETE', '/v1/received-clipboard', authorized=False)[0], 401)
        self.assertFalse(any('clipboard' in path.name for path in self.server.state.rglob('*')))

    def test_authenticated_address_snapshot_contains_no_tokens(self):
        device = hashlib.sha256(b'test token never persisted').hexdigest()
        self.server.note_authenticated_peer(device, '192.168.10.9')
        snapshot = json.loads((self.server.state / 'active-peers.json').read_text())
        self.assertEqual(snapshot[0]['host'], '192.168.10.9')
        self.assertNotIn('test token never persisted', json.dumps(snapshot))
        self.assertEqual((self.server.state / 'active-peers.json').stat().st_mode & 0o777, 0o600)
        self.server.note_authenticated_peer(device, '100.64.0.9')
        snapshot = json.loads((self.server.state / 'active-peers.json').read_text())
        self.assertEqual(snapshot[0]['host'], '100.64.0.9')
        for address in ('127.0.0.1', '0.0.0.0', '1.1.1.1', '100.128.1.1'):
            self.server.note_authenticated_peer('ignored', address)
        self.assertEqual(snapshot, json.loads((self.server.state / 'active-peers.json').read_text()))

    def test_reject_oversize_before_read(self):
        self.assertEqual(self.request('POST', '/v1/file?name=oversize', b'', {'Content-Length': str(9*1024**3)})[0], 400)
        self.assertFalse(list(self.server.downloads.glob('.fileweave-incoming-*')))


if __name__ == '__main__': unittest.main()
