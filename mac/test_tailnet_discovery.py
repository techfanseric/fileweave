import json
import unittest
from unittest.mock import Mock, patch

from tailnet_discovery import DISCOVERY_PORT, TailnetDiscovery, discovery_targets


class TailnetDiscoveryTests(unittest.TestCase):
    def test_only_online_android_peers_owned_by_the_same_user_are_announced_to(self):
        phone = dict(UserID=73, OS='android', Online=True, TailscaleIPs=['100.64.0.1'])
        status = {'BackendState': 'Running', 'Self': {'UserID': 73, 'TailscaleIPs': ['fd00::1', '100.127.255.254']},
                  'Peer': {str(i): {**phone, 'TailscaleIPs': [f'100.64.0.{i + 1}'], **fields}
                           for i, fields in enumerate((
                      {}, {'UserID': 74}, {'ShareeNode': True}, {'Online': False}, {'OS': 'macOS'},
                      {'TailscaleIPs': ['192.168.0.1']},
                  ))}}
        self.assertEqual(discovery_targets(status), ('100.127.255.254', ('100.64.0.1',)))
        status['BackendState'] = 'Stopped'
        self.assertEqual(discovery_targets(status), (None, ()))

    def test_announcement_uses_vpn_source_and_only_public_service_fields(self):
        discovery = TailnetDiscovery()
        discovery.cli = '/example'
        discovery._load = Mock(return_value=('100.99.1.2', ('100.99.2.3',)))
        with patch('tailnet_discovery.socket.socket') as make_socket:
            self.assertEqual(discovery.host(), '100.99.1.2')
            self.assertEqual(discovery.announce(8787, 'f' * 64), 15)
        discovery._load.assert_called_once_with()
        sender = make_socket.return_value.__enter__.return_value
        sender.bind.assert_called_once_with(('100.99.1.2', 0))
        payload, address = sender.sendto.call_args.args
        self.assertEqual(address, ('100.99.2.3', DISCOVERY_PORT))
        self.assertLessEqual(len(payload), 768)
        info = json.loads(payload)
        self.assertTrue(info.pop('name'))
        self.assertEqual(info, {'service': 'fileweave-mac', 'port': 8787, 'v': 1, 'pin': 'f' * 64})
