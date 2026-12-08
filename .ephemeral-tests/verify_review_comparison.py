from pathlib import Path
import hashlib
import json
import os
import re
import subprocess
import tempfile
import textwrap

source = Path('app/services/prompts/goal_review_pull_request.rb').read_text()
rendered = source.replace('{{pr_number}}', '1')
initial = textwrap.dedent(re.search(r'```bash\n(.*?)```', rendered, re.S)[1])
freshness = rendered[rendered.index('Immediately before posting'):]
final = textwrap.dedent(re.search(r'```bash\n(.*?)```', freshness, re.S)[1])
assert len(initial) < 10000 and len(final) < 2000
out = Path('tmp/test_prof/native-review-comparison.json')
out.parent.mkdir(parents=True, exist_ok=True)
env = dict(os.environ, GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull, GIT_TERMINAL_PROMPT='0')
proof = {'status': 'started', 'source_sha256': hashlib.sha256(source.encode()).hexdigest(),
         'native_fixture_only': True, 'external_provider_calls': False}

def command(args, cwd, extra=None, check=True):
    result = subprocess.run(args, cwd=cwd, env=dict(env, **(extra or {})),
                            text=True, capture_output=True, timeout=30)
    if check and result.returncode:
        raise RuntimeError(f'Native command failed ({result.returncode}): {result.stderr[:2000]}')
    return result

def git(cwd, *args):
    return command(['git', *args], cwd).stdout.strip()

try:
    with tempfile.TemporaryDirectory(prefix='review-comparison-') as directory:
        root = Path(directory)
        upstream = root / 'upstream'
        upstream.mkdir()
        git(upstream, 'init', '-b', 'main')
        git(upstream, 'config', 'user.name', 'Review fixture')
        git(upstream, 'config', 'user.email', 'review-fixture@example.invalid')
        (upstream / 'common.txt').write_text('common\n')
        git(upstream, 'add', 'common.txt')
        git(upstream, 'commit', '-m', 'fixture root')
        git(upstream, 'checkout', '-b', 'feature')
        for filename in ['feature.txt', 'feature_more.txt']:
            (upstream / filename).write_text(filename + '\n')
            git(upstream, 'add', filename)
            git(upstream, 'commit', '-m', 'fixture feature')
        head = git(upstream, 'rev-parse', 'HEAD')
        git(upstream, 'update-ref', 'refs/pull/1/head', head)
        git(upstream, 'checkout', 'main')
        (upstream / 'main.txt').write_text('base advance\n')
        git(upstream, 'add', 'main.txt')
        git(upstream, 'commit', '-m', 'fixture base')
        base = git(upstream, 'rev-parse', 'HEAD')
        review = root / 'review'
        command(['git', 'clone', '--depth', '1', '--branch', 'main', upstream.as_uri(), str(review)], root)
        git(review, 'fetch', '--depth', '1', 'origin', 'refs/pull/1/head')
        git(review, 'checkout', '--detach', 'FETCH_HEAD')
        assert git(review, 'rev-parse', '--is-shallow-repository') == 'true'
        before = command(['git', 'diff', '--name-only', f'{base}...{head}'], review, check=False)
        assert before.returncode != 0 and 'no merge base' in before.stderr
        proof.update(shallow_before=True, comparison_before_available=False, admitted_head=head, pinned_base=base)
        command(['bash', '-c', initial], review, {'base_ref': 'main'})
        files = git(review, 'diff', '--name-only', f'{base}...{head}').splitlines()
        assert files == ['feature.txt', 'feature_more.txt']
        proof['complete_feature_paths'] = files
        git(upstream, 'checkout', 'feature')
        (upstream / 'feature_more.txt').write_text('moved head\n')
        git(upstream, 'add', 'feature_more.txt')
        git(upstream, 'commit', '-m', 'fixture moved head')
        moved_head = git(upstream, 'rev-parse', 'HEAD')
        git(upstream, 'update-ref', 'refs/pull/1/head', moved_head)
        head_check = command(['bash', '-c', final], review,
                             {'base_ref': 'main', 'base_sha': base, 'head_sha': head}, check=False)
        proof['head_check_exit'] = head_check.returncode
        assert head_check.returncode == 1 and git(review, 'rev-parse', 'FETCH_HEAD') == moved_head
        proof['moved_head_rejected'] = True
        git(upstream, 'checkout', 'main')
        (upstream / 'main.txt').write_text('moved base\n')
        git(upstream, 'add', 'main.txt')
        git(upstream, 'commit', '-m', 'fixture moved base')
        moved_base = git(upstream, 'rev-parse', 'HEAD')
        base_check = command(['bash', '-c', final], review,
                             {'base_ref': 'main', 'base_sha': base, 'head_sha': moved_head}, check=False)
        proof['base_check_exit'] = base_check.returncode
        assert base_check.returncode == 1 and git(review, 'rev-parse', 'FETCH_HEAD') == moved_base
        proof['moved_base_rejected'] = True
        command(['bash', '-c', final], review,
                {'base_ref': 'main', 'base_sha': moved_base, 'head_sha': moved_head})
        assert git(review, 'rev-parse', 'HEAD') == head
        proof.update(fresh_pair_accepted=True, clone_HEAD_unchanged=True, status='passed')
except BaseException as error:
    proof.update(status='failed', diagnostic=str(error)[:2000])
    out.write_text(json.dumps(proof, indent=2))
    raise
out.write_text(json.dumps(proof, indent=2))
print(json.dumps(proof))
