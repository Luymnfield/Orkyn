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

    async def command(process):
        # Only the ephemeral client key is accepted. Run the same temporary-repo tests
        # through OpenSSH, including the stdin payload used for atomic saves.
        if not process.command:
            process.exit(1)
            return
        proc = await asyncio.create_subprocess_exec(
            "/bin/sh", "-c", process.command, cwd=root,
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
        out, err = await proc.communicate(await process.stdin.read())
        process.stdout.write(out)
        process.stderr.write(err)
        process.exit(proc.returncode)

    with tempfile.TemporaryDirectory() as root:
        async with asyncssh.listen('127.0.0.1', 0, server_factory=Loopback, server_host_keys=[host],
                                   process_factory=command, encoding=None) as server:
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
            for method in ["testProbeListReadWriteConflictAndInjectionSafety",
                           "testRemoteGitStatusStageDiffUnstageAndCommitAndCommand"]:
                test = await asyncio.create_subprocess_exec(
                    'xcrun', 'xctest', '-XCTest', 'ToolulaCoreTests.SSHRemoteClientTests/' + method,
                    str(Path('.build/debug/ToolulaCoreTests.xctest').resolve()),
                    env={**os.environ, 'ORKYN_TEST_SSH_CONFIG': str(config)}, stdout=asyncio.subprocess.PIPE,
                    stderr=asyncio.subprocess.STDOUT)
                result = (await test.communicate())[0].decode()
                print(result, flush=True)
                if test.returncode or 'Executed 1 test' not in result:
                    raise SystemExit(1)
            process = await asyncio.create_subprocess_exec(
                'xcrun', 'xctest', '-XCTest', 'ToolulaAITests.RemotePageTests',
                str(Path('.build/debug/ToolulaAITests.xctest').resolve()),
                env={**os.environ, 'ORKYN_TEST_SSH_CONFIG': str(config)})
            raise SystemExit(await process.wait())


if __name__ == '__main__':
    asyncio.run(check())
