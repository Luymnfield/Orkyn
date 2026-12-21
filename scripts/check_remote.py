"""Run after swift test. Use uv run --with asyncssh python scripts/check_remote.py."""
import asyncio
import os
from pathlib import Path
import tempfile

import asyncssh


async def check():
    client = asyncssh.generate_private_key('ssh-ed25519')
    host = asyncssh.generate_private_key('ssh-ed25519')

    class Loopback(asyncssh.SSHServer):
        def public_key_auth_supported(self):
            return True

        def validate_public_key(self, username, key):
            return username == 'orkyn-test' and key == client.convert_to_public()

        def connection_requested(self, dest_host, dest_port, orig_host, orig_port):
            return dest_host == '127.0.0.1' and dest_port >= 1024

    with tempfile.TemporaryDirectory() as root:
        async with asyncssh.listen('127.0.0.1', 0, server_factory=Loopback, server_host_keys=[host]) as server:
            port = server.get_port()
            private = Path(root, 'identity')
            private.write_bytes(client.export_private_key())
            private.chmod(0o600)
            known = Path(root, 'hosts')
            known.write_bytes(f'[127.0.0.1]:{port} '.encode() + host.export_public_key())
            config = Path(root, 'config')
            config.write_text(f'''Host orkyn-test
  HostName 127.0.0.1
  Port {port}
  User orkyn-test
  IdentityFile "{private}"
  UserKnownHostsFile "{known}"
  StrictHostKeyChecking yes
  BatchMode yes
  IdentitiesOnly yes
  IdentityAgent none
''')
            process = await asyncio.create_subprocess_exec(
                'xcrun', 'xctest', '-XCTest', 'ToolulaAITests.RemotePageTests',
                str(Path('.build/debug/ToolulaAITests.xctest').resolve()),
                env={**os.environ, 'ORKYN_TEST_SSH_CONFIG': str(config)})
            raise SystemExit(await process.wait())


if __name__ == '__main__':
    asyncio.run(check())
