import os
from pathlib import Path
import subprocess
import tempfile
import unittest

PUBLISH = Path('.github/workflows/publish.yml').read_text()
RELEASE = Path('.github/workflows/release.yml').read_text()
BASE = Path('.github/workflows/base-release.yml').read_text()


def script(workflow, step):
    body = workflow.split('      - name: ' + step + '\n', 1)[1].split('        run: |\n', 1)[1].split('\n      - ', 1)[0]
    lines = []
    for line in body.splitlines():
        if line and not line.startswith('          '):
            break
        lines.append(line[10:])
    return '\n'.join(lines)


class PublicationTest(unittest.TestCase):
    def run_step(self, body, variables, executable):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            for name, content in executable.items():
                f = path / name
                f.write_text('#!/bin/bash\n' + content + '\n')
                f.chmod(0o755)
            output = path / 'output'
            env = {**os.environ, **variables, 'PATH': temp + ':' + os.environ['PATH'], 'GITHUB_OUTPUT': str(output), 'GITHUB_REPOSITORY': 'owner/repo'}
            result = subprocess.run(['bash', '-c', body], env=env, text=True, capture_output=True)
            return result, output.read_text() if output.exists() else ''

    def test_selectors(self):
        body = script(PUBLISH, 'Validate selector and resolve exact ref')
        for selector, ref, tag in [('master', 'refs/heads/master', 'nightly'), ('latest', 'refs/heads/master', 'stable'), ('5.80', 'refs/tags/v5.80', 'v5.80')]:
            result, output = self.run_step(body, {'SELECTOR': selector}, {'git': 'exit 0'})
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn('ref=' + ref, output)
            self.assertIn('tag=' + tag, output)
            self.assertIn('omd=' + selector, output)
        for value in ('', 'bad', 'v5.80', 'master\nfoo'):
            result, _ = self.run_step(body, {'SELECTOR': value}, {'git': 'exit 0'})
            self.assertNotEqual(result.returncode, 0)
        result, _ = self.run_step(body, {'SELECTOR': '5.80'}, {'git': 'exit 2'})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Cannot resolve exact ref', result.stdout)

    def test_release_entry_rejects_channels(self):
        body = script(RELEASE, 'Validate selector and resolve exact ref')
        for selector in ('master', 'latest', 'vbad', 'v5.80.extra'):
            result, _ = self.run_step(body, {'SELECTOR': selector}, {'git': 'exit 0'})
            self.assertNotEqual(result.returncode, 0)
        result, output = self.run_step(body, {'SELECTOR': 'v5.80'}, {'git': 'exit 0'})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('ref=refs/tags/v5.80', output)
        self.assertIn('omd=5.80', output)

    def test_release_guard(self):
        body = Path('.github/scripts/omd-release-guard.sh').read_text()
        curl = '''if [[ "$*" == *ghcr.io/token* ]]; then echo '{"token":"x"}'; exit 0; fi
countfile="${GITHUB_OUTPUT}.count"
n=0; [ ! -f "$countfile" ] || n=$(cat "$countfile")
n=$((n+1)); echo "$n" > "$countfile"
if [ "$n" -le "$PRESENT" ]; then printf 200; else printf 404; fi'''
        for count, expected in [(0, 'publish=true'), (6, 'publish=false')]:
            result, output = self.run_step(body, {'TAG': 'v5.80', 'GH_ACTOR': 'actor', 'GH_TOKEN': 'token', 'PRESENT': str(count)}, {'curl': curl})
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn(expected, output)
        result, _ = self.run_step(body, {'TAG': 'v5.80', 'GH_ACTOR': 'actor', 'GH_TOKEN': 'token', 'PRESENT': '2'}, {'curl': curl})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('manually resolve', result.stdout)

    def test_build_and_manifest_contract(self):
        for workflow in (PUBLISH, RELEASE):
            self.assertIn('ref: ${{ needs.resolve.outputs.commit }}', workflow)
            self.assertIn('pull: true', workflow)
            self.assertIn('target: omd', workflow)
            self.assertNotIn('omd-labs-systemd-vm-base-', workflow)
            self.assertIn('needs: [resolve, build]', workflow)
            self.assertIn('queue: max', workflow)
            self.assertIn('cancel-in-progress: false', workflow)
        self.assertIn('--tag "$img:nightly" --tag "$img:latest"', PUBLISH)
        self.assertNotIn('nightly', RELEASE)
        self.assertNotIn('latest', RELEASE.replace('latest_', ''))
        self.assertIn('omd-labs-release-v{0}', PUBLISH)
        self.assertIn('omd-labs-release-{0}', RELEASE)

    def test_base_tag_validation(self):
        body = script(BASE, 'Validate tag and pin revision')
        for tag in ('base-2026.12.1', 'base-2026.01.10', 'base-2027.12.123'):
            result, output = self.run_step(body, {'TAG': tag}, {'git': 'echo abc123'})
            self.assertEqual(result.returncode, 0, tag + result.stderr)
            self.assertIn('release=' + tag[5:], output)
            self.assertIn('commit=abc123', output)
        for tag in ('base-2026.13.1', 'base-2026.00.1', 'base-2026.12.0', 'base-2026.12', 'base-0000.01.1',
                    'base-2026.1.1', 'base-26.12.1', 'base-2026.12.1-rc1', 'v2026.12.1', 'base-', ''):
            result, output = self.run_step(body, {'TAG': tag}, {'git': 'echo abc123'})
            self.assertNotEqual(result.returncode, 0, tag)
            self.assertIn('Invalid base tag', result.stdout)
            self.assertNotIn('release=', output)

    def group(self, workflow, **ctx):
        # Evaluate the workflow's concurrency group expression the way GitHub
        # does: && / || return their operands, format() fills {0}, {1}.
        expr = workflow.split('  group: ${{ ', 1)[1].split(' }}\n', 1)[0]
        expr = expr.replace('github.event.client_payload.omd_version', 'payload_version')
        expr = expr.replace('github.event_name', 'event_name').replace('github.ref_name', 'ref_name')
        expr = expr.replace('inputs.omd_version', 'omd_input').replace('inputs.version', 'version_input')
        expr = expr.replace('&&', ' and ').replace('||', ' or ')
        env = {'omd_input': '', 'payload_version': '', 'event_name': '', 'ref_name': '', 'version_input': ''}
        env.update(ctx)
        env['format'] = lambda fmt, *args: fmt.format(*args)
        return eval(expr, {'__builtins__': {}}, env)

    def test_concurrency_groups(self):
        pub = {s: self.group(PUBLISH, omd_input=s) for s in ('master', 'latest', '5.80', '5.82')}
        self.assertEqual(pub, {'master': 'omd-labs-daily', 'latest': 'omd-labs-stable',
                               '5.80': 'omd-labs-release-v5.80', '5.82': 'omd-labs-release-v5.82'})
        # A repository_dispatch payload selects the same group as a manual dispatch.
        self.assertEqual(self.group(PUBLISH, payload_version='master'), 'omd-labs-daily')
        # Both release entry points for one version share a queue.
        pushed = self.group(RELEASE, event_name='push', ref_name='v5.80')
        manual = self.group(RELEASE, event_name='workflow_dispatch', version_input='5.80')
        self.assertEqual(pushed, manual)
        self.assertEqual(pushed, pub['5.80'])
        # Base has its own literal group, distinct from every OMD group.
        self.assertIn('group: omd-labs-base-publication', BASE)
        self.assertNotIn('omd-labs-base-publication', set(pub.values()))
        for workflow in (BASE, PUBLISH, RELEASE):
            self.assertIn('queue: max', workflow)
            self.assertIn('cancel-in-progress: false', workflow)


if __name__ == '__main__':
    unittest.main()
