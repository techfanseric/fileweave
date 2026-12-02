"""Unicast the same public service hints as Bonjour to the user's online Android devices."""
import ipaddress
import json
import os
import socket
import subprocess
import threading
import time


DISCOVERY_PORT = 48787
TAILNET_IPV4 = ipaddress.ip_network('100.64.0.0/10')
CLI_PATHS = (
    '/usr/local/bin/tailscale', '/opt/homebrew/bin/tailscale',
    '/Applications/Tailscale.app/Contents/MacOS/Tailscale',
)


def tailnet_ip(node):
    for value in node.get('TailscaleIPs') or ():
        try:
            if ipaddress.ip_address(value) in TAILNET_IPV4:
                return value
        except ValueError:
            continue
    return None


def discovery_targets(status):
    if status.get('BackendState') != 'Running':
        return None, ()
    own = status.get('Self') or {}
    host = tailnet_ip(own)
    if not host or not own.get('UserID'):
        return host, ()
    phones = set()
    for peer in (status.get('Peer') or {}).values():
        if (peer.get('UserID') != own['UserID'] or peer.get('ShareeNode')
                or not peer.get('Online') or peer.get('OS', '').lower() != 'android'):
            continue
        address = tailnet_ip(peer)
        if address:
            phones.add(address)
    return host, tuple(sorted(phones))


class TailnetDiscovery:
    def __init__(self):
        self.cli = next((path for path in CLI_PATHS if os.access(path, os.X_OK)), None)
        self.lock = threading.Lock()
        self.expires = 0
        self.targets = (None, ())

    def snapshot(self):
        if not self.cli:
            return None, ()
        with self.lock:
            if time.monotonic() >= self.expires:
                self.targets = self._load()
                self.expires = time.monotonic() + 60
            return self.targets

    def _load(self):
        try:
            result = subprocess.run([self.cli, 'status', '--json'], stdout=subprocess.PIPE,
                                    stderr=subprocess.DEVNULL, check=True, timeout=3)
            return discovery_targets(json.loads(result.stdout))
        except (OSError, subprocess.SubprocessError, ValueError):
            return None, ()

    def host(self):
        return self.snapshot()[0]

    def announce(self, port, fingerprint):
        """Return seconds until the next announcement, or None for a LAN-only install."""
        if not self.cli:
            return None
        host, phones = self.snapshot()
        if not phones:
            return 60
        name = socket.gethostname().removesuffix('.local')[:63]
        payload = json.dumps({'service': 'fileweave-mac', 'v': 1, 'name': name,
                              'port': port, 'pin': fingerprint}, ensure_ascii=False).encode('utf-8')
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender:
                sender.bind((host, 0))
                for address in phones:
                    try:
                        sender.sendto(payload, (address, DISCOVERY_PORT))
                    except OSError:
                        continue
        except OSError:
            pass  # The VPN can disappear between reading its status and sending.
        return 15
