#!/usr/bin/env python3
"""Exercise the installed Claude Code and Orkyn helper against a local, scripted Messages API."""
import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import threading
import time
import uuid


class Model(BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['content-length'])))
        if 'messages' not in body or 'count_tokens' in self.path:
            self.send_error(404)
            return
        messages = json.dumps(body['messages'])
        tools = [t['name'] for t in body.get('tools', [])]
        name = None
        if 'Write' in tools and 'review-in-progress' in messages:
            # The Fleet integration test uses Claude Code to finish the interrupted file.
            file = Path(self.server.review_path.read_text().strip()) / 'review.txt'
            assert file.resolve().is_relative_to(self.server.review_path.parent)
            results = [block for message in body['messages'] if isinstance(message['content'], list)
                       for block in message['content'] if block.get('type') == 'tool_result']
            if not results:
                assert 'private-cli-diagnostic' not in messages and 'finish-review' in messages
                name, args = 'Read', dict(file_path=str(file))
            elif len(results) == 1:
                assert 'unfinished' in str(results[0])
                name, args = 'Write', dict(file_path=str(file), content='recovered\n')
        elif 'Agent' in tools and 'tool_result' not in messages and 'Run fixture test' in messages:
            name = 'Agent'
            args = dict(description='Check the fixture', prompt='child-fixture: Read sample.txt and confirm.',
                        subagent_type='test')
        elif 'Read' in tools and 'child-fixture' in messages and 'tool_result' not in messages:
            name = 'Read'
            args = dict(file_path=str(self.server.sample))
        self.respond(body, name, args if name else {})

    def respond(self, body, name, args, reply="fixture verified", *, input_tokens=42, output_tokens=9):
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.end_headers()

        def event(tag, **kwargs):
            payload = json.dumps(dict(type=tag, **kwargs))
            self.wfile.write(f'event: {tag}\ndata: {payload}\n\n'.encode())

        event('message_start', message=dict(id='msg_' + uuid.uuid4().hex, type='message', role='assistant',
              model=body['model'], content=[], stop_reason=None, stop_sequence=None,
              usage=dict(input_tokens=input_tokens, output_tokens=1)))
        if name:
            event('content_block_start', index=0, content_block=dict(type='tool_use', name=name,
                  id='toolu_' + uuid.uuid4().hex, input={}))
            event('content_block_delta', index=0, delta=dict(type='input_json_delta', partial_json=json.dumps(args)))
        else:
            event('content_block_start', index=0, content_block=dict(type='text', text=''))
            event('content_block_delta', index=0, delta=dict(type='text_delta', text=reply))
        event('content_block_stop', index=0)
        event('message_delta', delta=dict(stop_reason='tool_use' if name else 'end_turn', stop_sequence=None),
              usage=dict(output_tokens=output_tokens))
        event('message_stop')


def check(home, server, cli):
    project = home / "repo"
    project.mkdir()
    server.sample = project / "sample.txt"
    server.sample.write_text("test-only-fixture")
    binary = home / "bin"
    binary.mkdir()
    claude = shutil.which("claude")
    if not claude:
        raise RuntimeError("Claude Code not installed")
    # Use a private config and no inherited credentials or tools from the user's projects.
    options = [claude, '--setting-sources', 'project', '--strict-mcp-config', '--tools', 'Agent,Read',
               '--allowedTools', 'Agent,Read', '--max-turns', '4', '--agents',
               json.dumps({'test': dict(description='Read fixture', prompt='Only read sample.txt', tools=['Read'])})]
    wrapper = binary / "claude"
    wrapper.write_text('#!/bin/sh\nexec ' + shlex.join(options) + ' "$@"\n')
    wrapper.chmod(0o700)
    env = dict(PATH=str(binary) + ':/usr/bin:/bin:/usr/sbin:/sbin', HOME=str(home), TOOLULA_TEST_HOME=str(home),
               CLAUDE_CONFIG_DIR=str(home / '.claude'), ANTHROPIC_API_KEY='local-test-only',
               ANTHROPIC_BASE_URL=f'http://127.0.0.1:{server.server_port}', CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC='1',
               DISABLE_AUTOUPDATER='1', NO_PROXY='127.0.0.1')

    def call(*args, prompt=None):
        data = subprocess.check_output([cli, *args, '--json'], env=env, input=prompt, text=True, timeout=15)
        return json.loads(data)['result']

    call('project', 'add', '--path', str(project), '--kind', 'folder')
    sid = call('runtime', 'agent-submit', '--provider', 'claude', '--worktree', 'path:' + str(project),
               prompt='Run fixture test')['sessionId']
    for _ in range(120):
        time.sleep(0.2)
        session = call('runtime', 'agent-status', '--session', sid)
        if not session['busy']:
            break
    else:
        call('runtime', 'agent-cancel', '--session', sid)
        raise TimeoutError("Claude fixture did not finish")
    entries = session['entries']
    tools = [e for e in entries if e['kind'] == 'tool']
    assert [t['text'] for t in tools] == ['Agent', 'Read'], [e['kind'] for e in entries]
    parent, child = tools
    assert child['parentTool'] == parent['id'] and child['succeeded']
    assert 'test-only-fixture' in child['detail']
    assert parent['childTokens'] > 0 and parent['childState'] == 'completed'
    assert entries[0]['turnUsage']['tokens'] > 0 and entries[-1]['kind'] == 'assistant'
    print('PASS Claude Code → Agent → Read, child result, usage and parent link persisted')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--cli', type=Path, default=Path('.build/debug/toolula'))
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as temp, ThreadingHTTPServer(('127.0.0.1', 0), Model) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            check(Path(temp).resolve(), server, args.cli.resolve())
        finally:
            server.shutdown()
