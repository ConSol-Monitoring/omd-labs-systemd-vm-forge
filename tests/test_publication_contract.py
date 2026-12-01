import os
from pathlib import Path
import subprocess
import tempfile
import unittest

PUBLISH = Path('.github/workflows/publish.yml').read_text()
RELEASE = Path('.github/workflows/release.yml').read_text()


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


if __name__ == '__main__':
    unittest.main()
