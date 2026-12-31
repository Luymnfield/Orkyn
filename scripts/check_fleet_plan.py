#!/usr/bin/env python3
"""Exercise the real planner client, SQLite, isolated Git branches and runtime in a disposable home."""
import argparse
import json
import os
import shlex
import shutil
from check_claude_trace import Model as ClaudeModel
import subprocess
import tempfile
import threading
import time
import uuid
from http.server import ThreadingHTTPServer
from pathlib import Path

tasks = [
    dict(id=1, role="图库界面", task="实现缩略图网格和搜索栏，使用约定的图片索引接口。", acceptance="键盘可浏览结果，并能清空搜索。", dependsOn=[]),
    dict(id=2, role="图片索引", task="为图片元数据建立 SQLite 索引，通过内容哈希检测重复图片。", acceptance="同一图片导入两次只产生一条记录。", dependsOn=[]),
    dict(id=3, role="测试与性能", task="验证搜索与去重，测量大图库的加载时间。", acceptance="回归测试通过并附上性能报告。", dependsOn=[1, 2]),
    dict(id=4, role="代码审查", task="检查导入失败时的数据一致性和回归风险。", acceptance="逐项记录风险和复现步骤。", dependsOn=[1, 2]),
]
requests = []
reviews = []


class Model(ClaudeModel):
    def do_POST(self):
        if self.path.startswith('/v1/messages'):
            return super().do_POST()
        payload = json.loads(self.rfile.read(int(self.headers['content-length'])))
        assert self.path == '/v1/chat/completions' and 'tools' not in payload
        assert len(payload['messages']) == 2 and payload['messages'][0]['role'] == 'system'
        if 'dependsOn' in payload['messages'][0]['content']:
            assert '图片管理系统' in payload['messages'][1]['content']
            requests.append(payload)
            content = json.dumps(dict(title='图片管理系统', tasks=tasks, suggestedTokens=80000), ensure_ascii=False)
        else:
            assert 'Independently review' in payload['messages'][0]['content']
            evidence = json.loads(payload['messages'][1]['content'])
            assert 'diff --git' in evidence['diff'] and 'Ran 1 test' in evidence['output']
            assert 'failed integration' not in evidence['diff']
            reviews.append(evidence)
            content = json.dumps(dict(approved=True, summary='已核对差异及集成测试结果，未发现阻塞问题。'), ensure_ascii=False)
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.end_headers()
        for part in [content[:20], content[20:]]:
            event = dict(choices=[dict(delta=dict(content=part))])
            self.wfile.write(('data: ' + json.dumps(event) + '\n\n').encode())
        self.wfile.write(b'data: {"choices":[],"usage":{"prompt_tokens":70,"completion_tokens":30}}\n\n')
        self.wfile.write(b'data: [DONE]\n\n')


def test(home, port, failover, real_claude=False):
    app = home / "Orkyn.app"
    subprocess.run(["ditto", "build/selftest/Orkyn.app", app], check=True)
    subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string",
                    "com.toolula.plancheck." + uuid.uuid4().hex, app / "Contents/Info.plist"], check=True)
    subprocess.run(["codesign", "--force", "-s", "-", app], check=True)
    repo = home / "PhotoShelf"
    repo.mkdir()
    for args in [['init', '-b', 'main'], ['config', 'user.name', 'Test'], ['config', 'user.email', 'test@example.org'],
                 ['commit', '--allow-empty', '-m', 'Initial']]:
        subprocess.run(['git', *args], cwd=repo, check=True)
    (repo / 'test_integration.py').write_text('''import unittest
from pathlib import Path
class IntegrationTest(unittest.TestCase):
    def test_ui(self):
        if Path("ui.txt").exists():
            self.assertEqual(Path("ui.txt").read_text().strip(), "index", "failed integration")
''')
    subprocess.run(['git', 'add', 'test_integration.py'], cwd=repo, check=True)
    subprocess.run(['git', 'commit', '-m', 'Integration test'], cwd=repo, check=True)
    data = home / 'Toolula/Data'
    data.mkdir(parents=True)
    (data / 'providers.json').write_text(json.dumps([dict(id=str(uuid.uuid4()), name='Local test',
        baseURL=f'http://127.0.0.1:{port}/v1', needsKey=False, models=['planner'], enabledModels=['planner'], kind='openai')]))
    binary = home / "bin"
    binary.mkdir()
    mock = binary / "codex"
    mock.write_text('''#!/bin/sh
set -eu
test "$1" = app-server
read -r init
echo '{"id":1,"result":{}}'
read -r initialized
read -r start
echo '{"id":2,"result":{"thread":{"id":"REMOTE_ID"}}}'
read -r prompt
echo "$prompt" | grep -q 'project-wide-photo-rule'
quota_exit() {
    mkdir -p "$TOOLULA_TEST_HOME/.codex/sessions"
    echo '{"payload":{"type":"error","codex_error_info":"usage_limit_exceeded"}}' > "$TOOLULA_TEST_HOME/.codex/sessions/rollout-REMOTE_ID.jsonl"
    echo 'private-cli-diagnostic' >&2
    exit 23
}
case "$prompt" in
  *"approved integration test failed"*)
    echo "$start" | grep -q resume
    echo "$prompt" | grep -q 'failed integration'
    echo "$prompt" | grep -q 'grid-v1'
    echo "$prompt" | grep -q 'automaticProgress'
    "$TOOLULA_TEST_HOME/Orkyn.app/Contents/MacOS/toolula" fleet checkpoint --revision 1 --done grid-v2 --verification pending --next retest >/dev/null
    test -f ui.txt
    echo index > ui.txt
    echo repair >> "$TOOLULA_TEST_HOME/repairs"
    report="ImageGrid 已修复，等待自动复测。"
    ;;
  *)
# Synchronize each pair. A serialized dispatch cannot pass this barrier.
case "$prompt" in
  *"task #1 "*) own=1; other=2 ;;
  *"task #2 "*) own=2; other=1 ;;
  *"task #3 "*) own=3; other=4 ;;
  *"task #4 "*) own=4; other=3 ;;
  *) exit 5 ;;
esac
if test "$own" = 4 && test -f "$TOOLULA_TEST_HOME/no-credit"; then
    # No output, tool call, checkpoint or usage report from this worker.
    touch "$TOOLULA_TEST_HOME/started-4"
    quota_exit
fi
cli="$TOOLULA_TEST_HOME/Orkyn.app/Contents/MacOS/toolula"
if test "$own" = 1; then
    "$cli" fleet checkpoint --revision 0 --done grid-v1 --verification pending --blocker wrong-index --next repair >/dev/null
    if "$cli" fleet checkpoint --revision 0 --done stale --verification pending --next retry >/dev/null 2>&1; then exit 7; fi
    "$cli" fleet context --json | grep -q wrong-index
    "$cli" fleet send --to 2 --body '网格按图片 ID 渲染，请保留索引中的唯一标识。' >/dev/null
    "$cli" fleet send --to 3 --body '请验证空搜索和重复导入。' >/dev/null
fi
touch "$TOOLULA_TEST_HOME/started-$own"
for i in $(seq 1 100); do
    test -f "$TOOLULA_TEST_HOME/started-$other" && break
    sleep .05
done
test -f "$TOOLULA_TEST_HOME/started-$other"
if test "$own" = 2; then
    if "$cli" fleet context --json | grep -q grid-v1; then exit 8; fi
    "$cli" fleet inbox --json | grep -Fq '网格按图片 ID 渲染，请保留索引中的唯一标识。'
    "$cli" fleet send --to 1 --body '图片索引已支持按 ID 查询。' >/dev/null
    touch "$TOOLULA_TEST_HOME/replied"
elif test "$own" = 1; then
    for i in $(seq 1 100); do
        test -f "$TOOLULA_TEST_HOME/replied" && break
        sleep .05
    done
    "$cli" fleet inbox --json | grep -Fq '图片索引已支持按 ID 查询。'
elif test "$own" = 3; then
    echo "$prompt" | grep -Fq '请验证空搜索和重复导入。'
    echo "$prompt" | grep -q 'ImageGrid'
    echo "$prompt" | grep -q grid-v2
    if echo "$prompt" | grep -q wrong-index; then exit 9; fi
    "$cli" fleet context --json | grep -q mergedCommit
    echo "$prompt" | grep -Fq 'SQLite 索引已建立'
elif test "$own" = 4; then
    echo "$prompt" | grep -q 'ImageGrid'
    echo "$prompt" | grep -q grid-v2
    if echo "$prompt" | grep -q wrong-index; then exit 9; fi
    "$cli" fleet context --json | grep -q mergedCommit
    echo "$prompt" | grep -Fq 'SQLite 索引已建立'
    if echo "$prompt" | grep -Fq '请验证空搜索和重复导入。'; then exit 6; fi
fi
case "$prompt" in
  *"task #1 "*) echo broken > ui.txt; report="ImageGrid 已接入图片索引，请检查空搜索状态。" ;;
  *"task #2 "*) echo sql > db.txt; report="SQLite 索引已建立，请检查重复导入。" ;;
  *"task #3 "*) test -f ui.txt && test -f db.txt || exit 3; echo pass > tests.txt; report="已验证两项前置改动，测试报告已就绪。" ;;
  *"task #4 "*) test -f ui.txt && test -f db.txt || exit 4; echo pass > review.txt; report="两项前置改动均已合并，审查记录已就绪。" ;;
  *) exit 5 ;;
esac
    ;;
esac
echo '{"id":3,"result":{"turn":{"id":"turn-1"}}}'
if test -f "$TOOLULA_TEST_HOME/force-exit" && test "${own:-}" = 4; then
    echo unfinished > review.txt
    "$cli" fleet checkpoint --revision 0 --done review-started --verification pending --next finish-review >/dev/null
    echo '{"method":"thread/tokenUsage/updated","params":{"threadId":"REMOTE_ID","turnId":"turn-1","tokenUsage":{"total":{"totalTokens":50}}}}'
    echo '{"method":"item/completed","params":{"threadId":"REMOTE_ID","turnId":"turn-1","item":{"id":"part","type":"agentMessage","text":"review-in-progress"}}}'
    if test -f "$TOOLULA_TEST_HOME/force-quota"; then
        quota_exit
    fi
    echo 'private-cli-diagnostic' >&2
    exit 23
fi
total=200
case "$prompt" in *"approved integration test failed"*) total=350 ;; esac
echo '{"method":"thread/tokenUsage/updated","params":{"threadId":"REMOTE_ID","turnId":"turn-1","tokenUsage":{"total":{"totalTokens":'"$total"'}}}}'
echo '{"method":"item/completed","params":{"threadId":"REMOTE_ID","turnId":"turn-1","item":{"id":"msg","type":"agentMessage","text":"'"$report"'"}}}'
echo '{"method":"turn/completed","params":{"threadId":"REMOTE_ID","turn":{"id":"turn-1","status":"completed"}}}'
'''.replace("REMOTE_ID", str(uuid.uuid4())))
    mock.chmod(0o700)
    if failover:
        backup = binary / "claude"
        backup.write_text('''#!/bin/sh
set -eu
IFS= read -r line
for key in 'project-wide-photo-rule' 'grid-v2' 'task #4' 'SQLite' 'Acceptance criteria' 'mergedCommit'; do
    echo "$line" | grep -q "$key"
done
if echo "$line" | grep -q 'private-cli-diagnostic'; then exit 6; fi
if test -f "$TOOLULA_TEST_HOME/no-credit"; then
    test ! -f review.txt
    test -f ui.txt && test -f db.txt
    echo "$line" | grep -q '逐项记录风险和复现步骤'
else
    echo "$line" | grep -q 'finish-review'
    echo "$line" | grep -q 'review-in-progress'
    test "$(cat review.txt)" = unfinished
fi
echo recovered > review.txt
echo takeover >> "$TOOLULA_TEST_HOME/backups"
echo '{"type":"system","subtype":"init","session_id":"REMOTE_ID"}'
echo '{"type":"result","is_error":false,"result":"Recovered review","usage":{"input_tokens":100,"output_tokens":50}}'
'''.replace("REMOTE_ID", str(uuid.uuid4())))
        if real_claude:
            claude = shutil.which("claude")
            if not claude:
                raise RuntimeError("Claude Code not installed")
            command = shlex.join([claude, "--setting-sources", "project", "--strict-mcp-config",
                                  "--tools", "Read,Write", "--allowedTools", "Read,Write", "--max-turns", "4"])
            backup.write_text(f"""#!/bin/sh
set -eu
test "$(cat review.txt)" = unfinished
pwd > "$TOOLULA_TEST_HOME/review-path"
echo takeover >> "$TOOLULA_TEST_HOME/backups"
exec env -i HOME="$TOOLULA_TEST_HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
  CLAUDE_CONFIG_DIR="$TOOLULA_TEST_HOME/.claude" ANTHROPIC_API_KEY=local-test-only \
  ANTHROPIC_BASE_URL=http://127.0.0.1:{port} CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
  DISABLE_AUTOUPDATER=1 NO_PROXY=127.0.0.1 {command} "$@"
""")
        backup.chmod(0o700)
        (home / "force-exit").touch()
        if failover == "quota":
            (home / "force-quota").touch()
        elif failover == "empty":
            (home / "no-credit").touch()
    env = dict(os.environ, TOOLULA_TEST_HOME=str(home), PATH=str(binary) + ":/usr/bin:/bin:/usr/sbin:/sbin")
    tools = app / 'Contents/MacOS'

    def snapshot(name, *options):
        output = Path('build/fleet-check').resolve() / (name + '.png')
        output.parent.mkdir(exist_ok=True)
        output.unlink(missing_ok=True)
        subprocess.run([tools / 'Orkyn', '--snapshot', output, '--fleet-plan-test', *options,
                        '-AppleLanguages', '(zh-Hans)', '-appearance', 'light'], env=env, check=True, timeout=50)
        assert output.stat().st_size > 1024

    def fleet(*args):
        return json.loads(subprocess.check_output([tools / 'toolula', 'fleet', *args, '--json'],
                                                  env=env, timeout=15))['result']

    def runtime(*args):
        return json.loads(subprocess.check_output([tools / 'toolula', 'runtime', *args, '--json'],
                                                  env=env, timeout=15))['result']

    snapshot('plan', '--generate-plan', '--verify-plan')
    plan = fleet('plan', '--worktree', 'path:' + str(repo))
    assert plan['proposal']['tasks'] == tasks and not fleet('workers')
    snapshot('restored')
    assert len(requests) == 1 and not fleet('list')
    assert plan == fleet('plan', '--worktree', 'path:' + str(repo))
    print('PASS  streamed plan, restored draft, no worker before confirmation')
    assert plan['autoAdvance'] and plan['proposal']['suggestedTokens'] == 80000
    subprocess.run([tools / "toolula", "project", "memory", "--worktree", "path:" + str(repo),
                    "--save", "--revision", "0"], env=env, input="project-wide-photo-rule", text=True, check=True)
    snapshot('batch-1', '--launch-plan', '--verify-plan')
    for count in (2, 4):
        for _ in range(50):
            workers = fleet('workers')
            if len(workers) == count and all(w['status'] in ['in-review', 'merged'] for w in workers):
                break
            time.sleep(.1)
        else:
            raise AssertionError(workers)
        assert len(set(w['worktreeId'] for w in workers)) == count
        assert fleet('plan', '--run', plan['id']) == plan
        if count == 2:
            args = ('backup', '--run', plan['id'])
            assert fleet(*args)['provider'] == 'off'
            assert fleet(*args, '--provider', 'claude')['provider'] == 'claude'
            assert fleet('plan', '--run', plan['id'])['backup'] == 'claude'
            assert fleet(*args, '--provider', 'off')['provider'] == 'off'
            assert fleet('plan', '--run', plan['id']) == plan
            print('PASS  opt-in backup and revocation persist across CLI invocations')
        if count == 4:
            # No GUI and no second launch request until both downstream jobs are complete.
            notes = fleet('mailbox', '--run', plan['id'])
            assert len([m for m in notes if m['kind'] == 'handoff']) == 3 + int(bool(failover))
            if failover:
                assert (home / 'backups').read_text().splitlines() == ['takeover']
                event, = [m for m in notes if m['id'].startswith('recovery_')]
                assert event['body'].endswith('quota' if failover in ('quota', 'empty') else 'cli-exit'), event
            summaries = [m['body'] for m in notes if m['kind'] == 'result']
            assert len(summaries) == 2 and any('ImageGrid' in m for m in summaries) and any('SQLite' in m for m in summaries)
            assert not fleet('mailbox', '--run', plan['id'], '--unresolved')
            print("PASS  automatic dispatch while closed, two-way messages and scoped handoffs")
            snapshot('batch-2', '--verify-plan')
        for index, worker in enumerate(workers):
            if worker['status'] != 'merged':
                def current_check():
                    report = fleet('report', '--run', plan['id'])
                    return next(t for t in report['tasks'] if t.get('worker', {}).get('id') == worker['id'])['checks'][0]
                if current_check()['state'] != 'passed':
                    snapshot('recheck-' + str(count), '--verify-plan')
                check = current_check()
                assert check['state'] == 'passed' and check['testExit'] == 0 and check['review'], check
                if count == 2 and index == 1:
                    meter = fleet('budget', '--run', plan['id'])
                    assert meter['planning']['tokens'] == 100
                    assert sum(m['tokens'] for m in meter['workers'].values()) == 550, meter
                    paused = fleet('budget', '--run', plan['id'], '--usd', str(meter['total']['usd']))
                    assert paused['paused']
                fleet('adopt', '--worker', worker['id'])
                if count == 2 and index == 1:
                    snapshot('paused')
                    # The runtime must also gate follow-ups submitted directly to an existing session.
                    sid = worker['conversationId']
                    runtime('agent-submit', '--provider', 'codex', '--session', sid,
                            '--worktree', 'id:' + worker['worktreeId'], '--prompt', 'must remain queued')
                    subprocess.run([tools / 'toolula', 'runtime', 'agent-drain'], env=env, check=True, timeout=15)
                    active = runtime('agent-status')
                    assert len(active) == 1 and active[0]['id'] == sid and active[0]['state'] == 'queued', active
                    assert not runtime('agent-cancel', '--session', sid)['busy']
                    print('PASS  direct follow-up remains queued while capped and can be cancelled')
                    assert fleet('budget', '--run', plan['id'])['paused']
                    assert len(fleet('workers')) == 2
                    if failover:
                        assert fleet('backup', '--run', plan['id'], '--provider', 'claude')['provider'] == 'claude'
                        plan['backup'] = 'claude'
                    assert not fleet('budget', '--run', plan['id'], '--usd', '1')['paused']
                    print('PASS  cost limit holds dependent tasks across processes, raising it resumes dispatch')
                if count == 2 and index == 0:
                    assert len(fleet('workers')) == 2
        print('PASS  isolated workers, reviewed merges', count)
    assert fleet('list')[0]['status'] == 'completed'
    assert {p.name for p in repo.glob('*.txt')} == {'ui.txt', 'db.txt', 'tests.txt', 'review.txt'}
    print('PASS  later workers inherited both prerequisite changes')
    report = fleet('report', '--run', plan['id'])
    assert report['completed'] and all(t['mergedCommit'] for t in report['tasks'])
    for item in report['tasks']:
        assert any(p['state'] == 'returned' and p['lastResponse'] for p in item['progress'])
    # The intentionally cancelled follow-up belongs to whichever worker was adopted second.
    for index, item in enumerate(report['tasks'][:2]):
        expected = ['returned'] * (2 if index == 0 else 1)
        if item['worker']['conversationId'] == sid:
            expected.insert(0, 'cancelled')
        assert [p['state'] for p in item['progress']] == expected, item['progress']
    assert sum(p['state'] == 'cancelled' for t in report['tasks'] for p in t['progress']) == 1
    if failover:
        progress = report['tasks'][3]['progress']
        assert [(p['provider'], p['state']) for p in progress] == [('claude', 'returned'), ('codex', 'failed')]
        assert (repo / 'review.txt').read_text().strip() == 'recovered'
        if failover == 'empty':
            assert not progress[-1]['lastResponse'] and not report['tasks'][3]['checkpoints']
        print(f'PASS  {failover}, one takeover in the same checkout, both turns recorded and reviewed')
    print('PASS  project memory reaches all worktrees and repair, automatic progress for all tasks')
    history = report['tasks'][0]['checkpoints']
    assert [c['done'] for c in history] == ['grid-v2', 'grid-v1']
    assert 'blocker' not in history[0] and history[1]['blocker'] == 'wrong-index'
    print('PASS  checkpoint conflict, scoped context, repair refresh, handoff and history')
    assert (home / 'repairs').read_text().splitlines() == ['repair']
    assert len(reviews) >= 4
    meter = report['meter']
    assert len(meter['workers']) == 4 and len(meter['reviews']) == 4
    estimated = meter['total']['estimatedTokens']
    if failover == 'empty':
        assert estimated > 0
    else:
        assert estimated == 0
    expected = (1000 + estimated if failover == 'empty' else 1050) + len(reviews)*100
    reported = 0
    if real_claude:
        session = runtime("agent-status", "--session", report["tasks"][3]["worker"]["conversationId"])
        assert [e["text"] for e in session["entries"] if e["kind"] == "tool"] == ["Read", "Write"]
        usage = session["entries"][0]["turnUsage"]
        assert usage["tokens"] > 0 and usage["reportedUSD"] > 0
        expected -= 150  # Replace the scripted backup's usage with the CLI's observed usage.
        reported = usage["reportedUSD"]
        assert meter["total"]["tokens"] == expected + usage["tokens"], meter
        print("PASS  installed Claude Code resumed, read and saved the interrupted file using a local model fixture")
    else:
        assert meter['total']['tokens'] == expected, meter
    assert abs(meter['total']['usd'] - (expected*5/1000000 + reported)) < 1e-9
    (Path('build/fleet-check') / 'report.json').write_text(json.dumps(report, indent=2, ensure_ascii=False))
    print('PASS  one original-session repair, actual unittest runs, independent review and acceptance report')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--failover', nargs='?', const='exit', choices=['exit', 'quota', 'empty'],
                        help='Simulate exit, mid-turn quota exhaustion or no initial credit, then recover with a scripted Claude CLI.')
    parser.add_argument('--real-claude', action='store_true',
                        help='Use installed Claude Code with a local scripted Messages API as the quota backup.')
    args = parser.parse_args()
    if args.real_claude and args.failover != 'quota':
        parser.error("--real-claude requires --failover quota")
    with tempfile.TemporaryDirectory(prefix='pelorus-plan-') as temp, ThreadingHTTPServer(('127.0.0.1', 0), Model) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            server.review_path = Path(temp).resolve() / "review-path"
            test(Path(temp).resolve(), server.server_port, args.failover, args.real_claude)
        finally:
            server.shutdown()
