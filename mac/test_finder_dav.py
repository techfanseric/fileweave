import hashlib
import json
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

from finder_dav import PhoneStorage


class ListingCacheTests(unittest.TestCase):
    def phone(self):
        return PhoneStorage('192.168.1.9', 8791, 'a' * 64, 'paired-token', Path('/nonexistent/peers.json'))

    def listing(self, status=200):
        response = Mock()
        response.status = status
        payload = {'enabled': True, 'items': [{'name': 'photo.jpg', 'directory': False, 'size': 10}]}
        response.read.return_value = json.dumps(payload).encode()
        return response

    def test_stat_burst_after_listing_reads_phone_once(self):
        phone = self.phone()
        with patch.object(phone, 'request') as request:
            request.return_value.__enter__.return_value = self.listing()
            first = phone.list(['DCIM', 'Camera'])
            for _ in range(20):
                self.assertIs(phone.list(['DCIM', 'Camera']), first)
            self.assertEqual(request.call_count, 1)

    def test_listing_expires_and_errors_are_not_cached(self):
        phone = self.phone()
        with patch.object(phone, 'request') as request:
            request.return_value.__enter__.return_value = self.listing()
            phone.list(['Download'])
            later = time.monotonic() + 10
            with patch('finder_dav.time.monotonic', return_value=later):
                request.return_value.__enter__.return_value = self.listing(status=404)
                with self.assertRaises(Exception):
                    phone.list(['Download'])
                request.return_value.__enter__.return_value = self.listing()
                phone.list(['Download'])
            self.assertEqual(request.call_count, 3)


class FinderRouteTests(unittest.TestCase):
    def test_same_mount_uses_latest_authenticated_route_for_its_phone(self):
        with tempfile.TemporaryDirectory() as directory:
            peers = Path(directory) / 'active-peers.json'
            certificate = b'paired phone certificate'
            phone = PhoneStorage('192.168.1.9', 8791, hashlib.sha256(certificate).hexdigest(),
                                 'paired-token', peers)
            self.assertEqual(phone.current_host(), '192.168.1.9')
            peers.write_text(json.dumps([
                {'device': 'another phone', 'host': '100.65.0.1', 'seen': time.time()},
                {'device': phone.device, 'host': '100.66.0.1', 'seen': time.time() - 150},
                {'device': phone.device, 'host': '100.67.0.1', 'seen': time.time()},
            ]))
            with patch('finder_dav.http.client.HTTPSConnection') as connect:
                tailnet, original = Mock(), Mock()
                connect.side_effect = [tailnet, original]
                tailnet.sock.getpeercert.return_value = b'unpaired certificate'
                original.sock.getpeercert.return_value = certificate
                with phone.file('GET', ['example.txt'], None):
                    pass
                self.assertEqual([call.args[0] for call in connect.call_args_list],
                                 ['100.67.0.1', '192.168.1.9'])
                tailnet.request.assert_not_called()
                original.request.assert_called_once()
