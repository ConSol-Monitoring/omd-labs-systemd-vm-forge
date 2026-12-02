import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
SCRIPTS = ROOT / '.github/scripts'
WORKFLOWS = ROOT / '.github/workflows'
CORE = (WORKFLOWS / 'publish-core.yml').read_text()
PUBLISH = (WORKFLOWS / 'publish.yml').read_text()
RELEASE = (WORKFLOWS / 'release.yml').read_text()
BASE = (WORKFLOWS / 'base-release.yml').read_text()


def run(args, env=None, mocks=None):
    """Run a command with optional mock executables first on PATH."""
    with tempfile.TemporaryDirectory() as temp:
        path = Path(temp)
        for name, content in (mocks or {}).items():
            f = path / name
            f.write_text('#!/bin/bash\n' + content + '\n')
            f.chmod(0o755)
        output = path / 'output'
        full = {**os.environ, **(env or {}), 'PATH': temp + ':' + os.environ['PATH'], 'GITHUB_OUTPUT': str(output)}
        result = subprocess.run(args, env=full, text=True, capture_output=True, cwd=ROOT)
        return result, (output.read_text() if output.exists() else '')


def outputs(text):
    return dict(line.split('=', 1) for line in text.splitlines() if '=' in line)


class ResolveTest(unittest.TestCase):
    def resolve(self, version, os_name=''):
        return run(['bash', str(SCRIPTS / 'resolve-publication.sh')], {'VERSION': version, 'OS': os_name})

    def test_valid_versions(self):
        for version, kind in [('5.80', 'stable'), ('5.100', 'stable'), ('5.81.20261126', 'testing'), ('5.82.20270229', None)]:
            result, out = self.resolve(version)
            if kind is None:
                self.assertNotEqual(result.returncode, 0, 'impossible date 2027-02-29')
                continue
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            o = outputs(out)
            self.assertEqual((o['version'], o['kind']), (version, kind))
            self.assertEqual(json.loads(o['os_list']), ['rocky', 'debian'])

    def test_rejected_values(self):
        for value in ('', 'master', 'latest', 'nightly', 'testing', 'stable', 'v5.80', '5', '5.80.1', '5.81.2026112',
                      '5.81.202611260', '5.81-20261126', '5.81.20261340', '5.81.20260230', '5.80\n5.81', ' 5.80'):
            result, out = self.resolve(value)
            self.assertNotEqual(result.returncode, 0, repr(value))
            self.assertEqual(out, '', repr(value))

    def test_os_selection(self):
        for os_name, expected in (('', ['rocky', 'debian']), ('rocky', ['rocky']), ('debian', ['debian'])):
            result, out = self.resolve('5.80', os_name)
            self.assertEqual(result.returncode, 0, result.stdout)
            self.assertEqual(json.loads(outputs(out)['os_list']), expected)
        for bad in ('ubuntu', 'Rocky', 'rocky debian', 'all'):
            result, _ = self.resolve('5.80', bad)
            self.assertNotEqual(result.returncode, 0, bad)


MOCK_CURL = r'''
args=("$@"); out=""; url=""
for ((i=0;i<${#args[@]};i++)); do
  [ "${args[i]}" = -o ] && out=${args[i+1]}
  case "${args[i]}" in https://*) url=${args[i]};; esac
done
case "$url" in
  https://ghcr.io/token) echo '{"token":"t"}'; exit 0;;
esac
key=${url#https://ghcr.io/v2/consol-monitoring/omd-labs-systemd-vm-forge/omd-labs-systemd-vm-}
key=${key/\/manifests\//:}
code=$(jq -r --arg k "$key" '.[$k].code // 404' <<<"$REGISTRY")
jq -c --arg k "$key" '.[$k].body // {}' <<<"$REGISTRY" > "$out"
printf '%s' "$code"
'''
INDEX_BOTH = {'manifests': [{'platform': {'architecture': 'amd64'}}, {'platform': {'architecture': 'arm64'}}]}
INDEX_AMD = {'manifests': [{'platform': {'architecture': 'amd64'}}]}


class ReleaseStateTest(unittest.TestCase):
    def state(self, registry, os_list='["rocky","debian"]', version='5.80'):
        return run(['bash', str(SCRIPTS / 'release-state.sh')],
                   {'VERSION': version, 'OS_LIST': os_list, 'GH_ACTOR': 'a', 'GH_TOKEN': 't', 'REGISTRY': json.dumps(registry)},
                   {'curl': MOCK_CURL})

    def build_os(self, out):
        return json.loads(outputs(out)['build_os'])

    def test_absent_builds_both(self):
        result, out = self.state({})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.build_os(out), ['rocky', 'debian'])

    def test_complete_for_one_distribution_only(self):
        result, out = self.state({'rocky:5.80': {'code': 200, 'body': INDEX_BOTH}})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.build_os(out), ['debian'])

    def test_all_complete_builds_nothing(self):
        reg = {f'{o}:5.80': {'code': 200, 'body': INDEX_BOTH} for o in ('rocky', 'debian')}
        result, out = self.state(reg)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(self.build_os(out), [])

    def test_only_requested_distribution_is_checked(self):
        result, out = self.state({'rocky:5.80': {'code': 500}}, os_list='["debian"]')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.build_os(out), ['debian'])

    def test_incomplete_fails_closed(self):
        for reg in ({'rocky:5.80': {'code': 200, 'body': INDEX_AMD}},
                    {'rocky:5.80-amd64': {'code': 200}},
                    {'debian:5.80-arm64': {'code': 200}}):
            result, out = self.state(reg)
            self.assertNotEqual(result.returncode, 0, reg)
            self.assertIn('manually resolve', result.stdout)
            self.assertEqual(out, '')

    def test_registry_error_fails_closed(self):
        for reg in ({'rocky:5.80': {'code': 500}}, {'debian:5.80-amd64': {'code': 503}}):
            result, _ = self.state(reg)
            self.assertNotEqual(result.returncode, 0, reg)
            self.assertIn('refusing to publish', result.stdout)


class TagsTest(unittest.TestCase):
    IMAGE = 'ghcr.io/o/r/img'

    def tags(self, kind, docker):
        return run(['bash', str(SCRIPTS / 'publication-tags.sh')], {'KIND': kind, 'VERSION': '5.81.20261126', 'IMAGE': self.IMAGE}, {'docker': docker})

    def test_testing_new_version_writes_all_tags_together(self):
        result, _ = self.tags('testing', 'echo "ERROR: ...: not found" >&2; exit 1')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.split('\n')[:-1], [f'--tag {self.IMAGE}:{t}' for t in ('5.81.20261126', 'testing', 'nightly', 'latest')])

    def test_testing_existing_dated_tag_is_kept(self):
        result, _ = self.tags('testing', 'exit 0')
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout.split('\n')[:-1], [f'--tag {self.IMAGE}:{t}' for t in ('testing', 'nightly', 'latest')])

    def test_registry_error_fails(self):
        result, _ = self.tags('testing', 'echo "connection refused" >&2; exit 1')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, '')

    def test_stable_moves_only_stable(self):
        result, _ = self.tags('stable', 'exit 99')
        self.assertEqual(result.stdout.split('\n')[:-1], [f'--tag {self.IMAGE}:5.81.20261126', f'--tag {self.IMAGE}:stable'])


class WorkflowContractTest(unittest.TestCase):
    def test_queues(self):
        for workflow in (PUBLISH, RELEASE):
            self.assertIn('group: omd-labs-publication', workflow)
        self.assertIn('group: omd-labs-base-publication', BASE)
        for workflow in (BASE, PUBLISH, RELEASE):
            self.assertIn('queue: max', workflow)
            self.assertIn('cancel-in-progress: false', workflow)

    def test_sources(self):
        self.assertIn('ref: refs/heads/master', PUBLISH)
        self.assertIn('ref: refs/tags/v${{ needs.meta.outputs.version }}', RELEASE)
        self.assertIn('version=${TAG#v}', RELEASE)
        self.assertIn("tags: ['v*']", RELEASE)
        self.assertNotIn('ref: ${{ github.ref', CORE)

    def test_core_builds_by_digest_with_fresh_base_and_labels(self):
        self.assertIn('pull: true', CORE)
        self.assertIn('push-by-digest=true', CORE)
        self.assertIn('target: omd', CORE)
        self.assertIn('OMD_VERSION=${{ needs.resolve.outputs.version }}', CORE)
        self.assertIn('org.opencontainers.image.version=${{ needs.resolve.outputs.version }}', CORE)
        self.assertIn('org.opencontainers.image.revision=${{ needs.resolve.outputs.commit }}', CORE)
        self.assertIn('ref: ${{ needs.resolve.outputs.commit }}', CORE)
        self.assertNotIn('omd-labs-systemd-vm-base-', CORE)

    def test_manifest_writes_tags_in_one_operation_from_digests(self):
        self.assertIn('needs: [resolve, build]', CORE)
        self.assertEqual(CORE.count('imagetools create'), 1)
        self.assertIn('publication-tags.sh', CORE)
        self.assertIn('$IMAGE@', CORE)

    def test_no_branch_words_as_selectors(self):
        for text in (CORE, PUBLISH, RELEASE):
            self.assertNotIn("'master'", text)
            self.assertNotIn("== 'latest'", text)
            self.assertNotIn('omd-labs-daily', text)
            self.assertNotIn('omd-labs-stable', text)
            self.assertNotIn(':v${', text)


class LatestTestingVersionTest(unittest.TestCase):
    ROCKY = '<a href="omd-5.81.20261201-labs-edition.rhel10.x86_64.rpm">x</a>\n<a href="omd-5.81.20261202-labs-edition.rhel10.x86_64.rpm">x</a>\n<a href="omd-5.9.20261203-labs-edition.rhel10.x86_64.rpm">x</a>\n<a href="omd-5.70-labs-edition-rhel10.x86_64.rpm">x</a>'
    DEBIAN = 'Package: omd-5.81.20261201-labs-edition\nPackage: omd-5.81.20261202-labs-edition\nPackage: omd-labs-edition-daily\nVersion: 5.81.20261202'

    def latest(self, os_name, arch, body, curl_exit=0):
        mock = f"echo \"$@\" > \"$GITHUB_OUTPUT.args\"; cat <<'EOF'\n{body}\nEOF\nexit {curl_exit}"
        return run(['bash', str(SCRIPTS / 'latest-testing-version.sh')], {'OS': os_name, 'ARCH': arch}, {'curl': mock})

    def test_newest_by_version_order_not_text_order(self):
        result, _ = self.latest('rocky', 'amd64', self.ROCKY)
        self.assertEqual(result.stdout.strip(), '5.81.20261202')
        result, _ = self.latest('debian', 'arm64', self.DEBIAN)
        self.assertEqual(result.stdout.strip(), '5.81.20261202')

    def test_stable_and_other_names_are_ignored(self):
        result, _ = self.latest('rocky', 'amd64', '<a href="omd-5.80-labs-edition.rhel10.x86_64.rpm">x</a>')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('No testing version found', result.stderr)

    def test_unreachable_repository_fails(self):
        result, _ = self.latest('rocky', 'amd64', '', curl_exit=22)
        self.assertNotEqual(result.returncode, 0)

    def test_unsupported_target(self):
        result, _ = self.latest('ubuntu', 'amd64', '')
        self.assertNotEqual(result.returncode, 0)

    def test_ci_uses_it_and_never_a_channel_word(self):
        ci = (WORKFLOWS / 'ci.yml').read_text()
        self.assertIn('latest-testing-version.sh', ci)
        self.assertNotIn('omd=master', ci)


class BuilderContractTest(unittest.TestCase):
    def test_digest_push_has_a_container_builder(self):
        core = (WORKFLOWS / 'publish-core.yml').read_text()
        self.assertIn('push-by-digest=true', core)
        self.assertLess(core.index('docker/setup-buildx-action'), core.index('docker/build-push-action'))


class ReleaseSourceGuardTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        git = lambda cwd, *a: subprocess.run(['git', *a], cwd=cwd, check=True, capture_output=True, text=True,
                                             env={**os.environ, 'GIT_AUTHOR_NAME': 't', 'GIT_AUTHOR_EMAIL': 't@t',
                                                  'GIT_COMMITTER_NAME': 't', 'GIT_COMMITTER_EMAIL': 't@t'})
        self.git = git
        git(base, 'init', '-q', '-b', 'master', 'origin')
        self.origin = base / 'origin'
        git(self.origin, 'commit', '-q', '--allow-empty', '-m', 'on master')
        git(self.origin, 'tag', 'v5.80')
        git(self.origin, 'checkout', '-q', '-b', 'feature')
        git(self.origin, 'commit', '-q', '--allow-empty', '-m', 'only on feature')
        git(self.origin, 'tag', 'v5.82')
        git(self.origin, 'checkout', '-q', 'master')
        git(base, 'clone', '-q', str(self.origin), 'clone')
        self.clone = base / 'clone'

    def tearDown(self):
        self.tmp.cleanup()

    def guard(self, version):
        env = {**os.environ, 'VERSION': version, 'GITHUB_OUTPUT': str(Path(self.tmp.name) / 'out')}
        return subprocess.run(['bash', str(SCRIPTS / 'release-source-guard.sh')], cwd=self.clone, env=env,
                              text=True, capture_output=True)

    def test_tag_on_master_passes(self):
        self.assertEqual(self.guard('5.80').returncode, 0)

    def test_tag_only_on_another_branch_is_refused(self):
        result = self.guard('5.82')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('not on the master branch', result.stderr)

    def test_missing_tag_is_refused(self):
        result = self.guard('5.90')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('does not exist', result.stderr)

    def test_release_workflow_runs_the_guard_before_publishing(self):
        meta = RELEASE.split('  release:')[0]
        self.assertIn('fetch-depth: 0', meta)
        self.assertIn('release-source-guard.sh', meta)


class MatrixTest(unittest.TestCase):
    def test_matrix_follows_selected_distributions(self):
        line = next(l for l in CORE.splitlines() if "matrix=$(jq -c" in l)
        expr = line.split("jq -c '", 1)[1].rsplit("' <<<", 1)[0]
        for build_os, expected in (('["rocky","debian"]', 4), ('["debian"]', 2), ('[]', 0)):
            result = subprocess.run(['jq', '-c', expr], input=build_os, text=True, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            matrix = json.loads(result.stdout)
            self.assertEqual(len(matrix), expected)
            self.assertEqual({(m['os'], m['arch']) for m in matrix}, {(o, a) for o in json.loads(build_os) for a in ('amd64', 'arm64')})


class InstallerAndWebhookTest(unittest.TestCase):
    def test_installer_rejects_channel_words(self):
        for value in ('master', 'latest', 'nightly', 'testing', 'stable', 'v5.80', '5.81.2026', ''):
            result, _ = run(['bash', str(ROOT / 'scripts/install_omd.sh'), 'rocky', value])
            self.assertEqual(result.returncode, 1, value)
            self.assertIn('is invalid', result.stderr)

    def test_installer_package_name_is_the_version(self):
        text = (ROOT / 'scripts/install_omd.sh').read_text()
        self.assertIn('echo "omd-${1}-labs-edition"', text)
        self.assertNotIn('omd-labs-edition-daily', text)

    def webhook(self, *args):
        return run([str(ROOT / 'omd-pipeline-webhook.sh'), '--app-id', '1', '--pem', 'x PRIVATE KEY x', '--dry-run', *args])

    def test_webhook_payload(self):
        result, _ = self.webhook('--omd-version', '5.81.20261126')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('{"event_type":"omd-published","client_payload":{"omd_version":"5.81.20261126"}}', result.stdout)
        result, _ = self.webhook('--omd-version', '5.80', '--os', 'debian')
        self.assertIn('"omd_version":"5.80","os":"debian"', result.stdout)

    def test_webhook_rejects_old_selectors(self):
        for value in ('master', 'latest', 'nightly', 'testing', 'stable', 'v5.80', '5.81.2026'):
            result, _ = self.webhook('--omd-version', value)
            self.assertEqual(result.returncode, 2, value)
        result, _ = self.webhook('--omd-version', '5.80', '--os', 'ubuntu')
        self.assertEqual(result.returncode, 2)


if __name__ == '__main__':
    unittest.main()
