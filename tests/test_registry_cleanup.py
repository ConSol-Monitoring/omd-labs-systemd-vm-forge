import datetime
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
import urllib.parse
import urllib.request
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent.parent
WORKFLOWS = ROOT / '.github/workflows'
spec = importlib.util.spec_from_file_location('registry_cleanup', ROOT / '.github/scripts/registry-cleanup.py')
cleanup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cleanup)

NOW = datetime.datetime(2027, 1, 31, 12, 0, tzinfo=datetime.timezone.utc)
OLD, YOUNG = 30, 1
OCI_INDEX, DOCKER_LIST = cleanup.INDEX_TYPES
OCI_IMAGE, DOCKER_IMAGE = cleanup.IMAGE_TYPES
OCI_CONFIG, DOCKER_CONFIG = cleanup.CONFIG_TYPES
ROCKY, DEBIAN = cleanup.PACKAGES['omd']
ALLOWED = {'GITHUB_ACTIONS': 'true', 'GITHUB_REF': 'refs/heads/master',
           'GITHUB_WORKFLOW_REF': 'o/r/.github/workflows/registry-cleanup.yml@refs/heads/master'}


def encode(doc):
    return json.dumps(doc, sort_keys=True).encode()


def sha(body):
    return 'sha256:' + hashlib.sha256(body).hexdigest()


class Pkg:
    """In-memory package: manifests, blobs and versions."""

    def __init__(self, docker=False):
        self.docker = docker
        self.versions, self.manifests, self.blobs = [], {}, {}
        self.serial = 0

    def add(self, doc, tags=(), age=OLD):
        body = encode(doc)
        digest = sha(body)
        self.manifests[digest] = body
        self.serial += 1
        stamp = (NOW - datetime.timedelta(days=age)).strftime('%Y-%m-%dT%H:%M:%SZ')
        self.versions.append({'id': self.serial, 'name': digest, 'created_at': stamp, 'updated_at': stamp,
                              'metadata': {'container': {'tags': list(tags)}}})
        return digest

    def image(self, arch, tags=(), age=OLD, content=None, **override):
        self.serial += 1
        blob = encode(content or {'os': 'linux', 'architecture': arch, 'n': self.serial})
        self.blobs[sha(blob)] = blob
        doc = {'schemaVersion': 2, 'mediaType': DOCKER_IMAGE if self.docker else OCI_IMAGE,
               'config': {'mediaType': DOCKER_CONFIG if self.docker else OCI_CONFIG, 'digest': sha(blob), 'size': len(blob)},
               'layers': [{'mediaType': 'application/vnd.oci.image.layer.v1.tar+gzip', 'digest': sha(b'layer'), 'size': 5}]}
        doc.update(override)
        return self.add(doc, tags, age)

    def child(self, digest, arch):
        body = self.manifests.get(digest, b'')
        return {'mediaType': DOCKER_IMAGE if self.docker else OCI_IMAGE, 'digest': digest, 'size': len(body),
                'platform': {'os': 'linux', 'architecture': arch}}

    def index(self, amd, arm, tags=(), age=OLD, entries=None, **override):
        doc = {'schemaVersion': 2, 'mediaType': DOCKER_LIST if self.docker else OCI_INDEX,
               'manifests': entries if entries is not None else [self.child(amd, 'amd64'), self.child(arm, 'arm64')]}
        doc.update(override)
        return self.add(doc, tags, age)

    def pair(self, tags=(), age=OLD):
        amd, arm = self.image('amd64', age=age), self.image('arm64', age=age)
        return self.index(amd, arm, tags, age), amd, arm

    def version(self, digest):
        return next(v for v in self.versions if v['name'] == digest)

    def drop(self, digest):
        self.versions.remove(self.version(digest))

    def tag(self, digest, *tags):
        self.version(digest)['metadata']['container']['tags'].extend(tags)

    def names(self):
        return {v['name'] for v in self.versions}


class Registry:
    """Stand-in for cleanup.http covering the packages API and the registry."""

    def __init__(self, page=100, **packages):
        self.packages = {ROCKY: Pkg(), DEBIAN: Pkg()}
        self.packages.update(packages)
        self.page = page
        self.log = []
        self.hook = None  # (method, url) -> response or None

    def __call__(self, method, url, headers):
        self.log.append((method, url))
        if self.hook:
            answer = self.hook(method, url)
            if answer is not None:
                return answer
        parts = urllib.parse.urlsplit(url)
        query = dict(urllib.parse.parse_qsl(parts.query))
        if parts.path == '/token':
            return 200, {}, b'{"token":"t"}'
        if parts.netloc == 'api.github.com':
            tail = parts.path.split('/packages/container/')[1].split('/')
            pkg = self.packages[urllib.parse.unquote(tail[0]).split('/')[1]]
            if len(tail) == 1:
                return 200, {}, encode({'version_count': len(pkg.versions)})
            if method == 'DELETE':
                found = [v for v in pkg.versions if v['id'] == int(tail[2])]
                if not found:
                    return 404, {}, b''
                pkg.versions.remove(found[0])
                return 204, {}, b''
            number = int(query.get('page', 1))
            chunk = pkg.versions[(number - 1) * self.page:number * self.page]
            link = {}
            if number * self.page < len(pkg.versions):
                link = {'link': f'<https://api.github.com{parts.path}?page={number + 1}>; rel="next"'}
            return 200, link, encode(chunk)
        tail = parts.path.split('/')
        pkg = self.packages[tail[4]]
        tags = {t: v['name'] for v in pkg.versions for t in v['metadata']['container']['tags']}
        if tail[5] == 'tags':
            names = sorted(tags)
            start = int(query.get('last', 0))
            link = {}
            if start + self.page < len(names):
                link = {'link': f'<{parts.path}?last={start + self.page}>; rel="next"'}
            return 200, link, encode({'tags': names[start:start + self.page]})
        reference = urllib.parse.unquote(tail[6])
        store = pkg.manifests if tail[5] == 'manifests' else pkg.blobs
        body = store.get(tags.get(reference, reference))
        return (200, {}, body) if body is not None else (404, {}, b'')

    def deletes(self):
        return [url for method, url in self.log if method == 'DELETE']


def run(registry, *args, env=None, family='omd'):
    with tempfile.TemporaryDirectory() as temp:
        summary = Path(temp) / 'summary'
        full = {'GH_TOKEN': 't', 'GITHUB_STEP_SUMMARY': str(summary), 'GITHUB_ACTIONS': '', 'GITHUB_REF': '',
                'GITHUB_WORKFLOW_REF': '', **(env or {})}
        out, err = io.StringIO(), io.StringIO()
        with patch.dict(os.environ, full), patch.object(cleanup, 'http', registry), redirect_stdout(out), redirect_stderr(err):
            code = cleanup.main(['--family', family, *args], now=NOW)
        return code, out.getvalue() + err.getvalue(), summary.read_text() if summary.exists() else ''


def delete(registry, **kw):
    return run(registry, '--delete', env=ALLOWED, **kw)


def standard():
    """One superseded build, one current one: the state seen live."""
    pkg = Pkg()
    old = pkg.pair()
    current = pkg.pair(tags=('testing', 'latest'))
    return pkg, old, current


class ListingTest(unittest.TestCase):
    def test_multi_page_listings_and_only_the_four_packages(self):
        pkg, old, current = standard()
        pkg.pair(tags=('stable', '5.80'))
        registry = Registry(page=2, **{ROCKY: pkg})
        code, out, _ = delete(registry)
        self.assertEqual(code, 0, out)
        self.assertEqual(len(pkg.versions), 6)
        self.assertTrue(any('page=2' in u for _, u in registry.log))
        self.assertTrue(any('last=2' in u for _, u in registry.log))
        for _, url in registry.log:
            plain = urllib.parse.unquote(url)
            if '/packages/' in plain or '/v2/' in plain:
                self.assertTrue(any(f'{cleanup.REPOSITORY}/{name}' in plain for name in cleanup.PACKAGES['omd']), url)

    def test_families(self):
        self.assertEqual(sorted(sum(cleanup.PACKAGES.values(), ())),
                         sorted(f'omd-labs-systemd-vm-{n}' for n in ('rocky', 'debian', 'base-rocky', 'base-debian')))
        with self.assertRaises(SystemExit), redirect_stderr(io.StringIO()):
            cleanup.main(['--family', 'ocd'])

    def failing(self, mutate, message):
        pkg, _, _ = standard()
        other, _, _ = standard()
        registry = Registry(**{ROCKY: pkg, DEBIAN: other})
        registry.hook = mutate(registry, pkg)
        before = pkg.names()
        code, out, _ = delete(registry)
        self.assertEqual(code, 1, out)
        self.assertIn(message, out)
        self.assertEqual(pkg.names(), before)
        self.assertEqual(len(other.versions), 3, 'the other package is still processed\n' + out)

    def test_repeated_page_url(self):
        def mutate(registry, pkg):
            def hook(method, url):
                if 'rocky/versions' in url:
                    return 200, {'link': f'<{url}>; rel="next"'}, encode(pkg.versions)
            return hook
        self.failing(mutate, 'repeats page')

    def test_next_page_on_another_host(self):
        def mutate(registry, pkg):
            def hook(method, url):
                if 'rocky/versions' in url:
                    return 200, {'link': '<https://example.org/x>; rel="next"'}, encode(pkg.versions)
            return hook
        self.failing(mutate, 'another host')

    def test_duplicate_entry(self):
        def mutate(registry, pkg):
            def hook(method, url):
                if 'rocky/versions' in url:
                    return 200, {}, encode(pkg.versions + pkg.versions[:1])
            return hook
        self.failing(mutate, 'listed twice')

    def test_differing_double_read(self):
        def mutate(registry, pkg):
            seen = []
            def hook(method, url):
                if 'rocky/versions' in url:
                    seen.append(url)
                    if len(seen) == 2:
                        pkg_copy = json.loads(json.dumps(pkg.versions))
                        pkg_copy[0]['updated_at'] = '2027-01-01T00:00:00Z'
                        return 200, {}, encode(pkg_copy)
            return hook
        self.failing(mutate, 'readings differ')

    def test_version_count_disagrees(self):
        def mutate(registry, pkg):
            def hook(method, url):
                if url.endswith('systemd-vm-rocky'):
                    return 200, {}, encode({'version_count': 9})
            return hook
        self.failing(mutate, 'reports 9 versions')

    def test_failed_page_manifest_and_config(self):
        for fragment in ('rocky/versions', 'rocky/tags/list', 'rocky/manifests/sha256', 'rocky/blobs/', 'rocky/manifests/testing'):
            def mutate(registry, pkg, fragment=fragment):
                return lambda method, url: (500, {}, b'') if fragment in urllib.parse.unquote(url) else None
            self.failing(mutate, 'HTTP 500')

    def test_failed_second_page(self):
        pkg, _, _ = standard()
        registry = Registry(page=2, **{ROCKY: pkg})
        registry.hook = lambda m, u: (502, {}, b'') if 'page=2' in u else None
        code, out, _ = delete(registry)
        self.assertEqual((code, registry.deletes()), (1, []), out)

    def test_network_error(self):
        def mutate(registry, pkg):
            def hook(method, url):
                if 'rocky/tags' in url:
                    raise OSError('timed out')
            return hook
        self.failing(mutate, 'timed out')

    def test_digest_mismatch(self):
        def mutate(registry, pkg):
            return lambda m, u: (200, {}, b'{}') if 'rocky/manifests/sha256' in u else None
        self.failing(mutate, 'does not match its digest')

    def test_tag_listing_disagreement(self):
        def mutate(registry, pkg):
            def hook(method, url):
                if 'rocky/tags/list' in url:
                    return 200, {}, encode({'tags': ['testing']})
            return hook
        self.failing(mutate, 'disagree')

    def test_no_authorization_on_cross_host_redirect(self):
        handler = cleanup.DropAuthOnRedirect()
        source = urllib.request.Request('https://ghcr.io/v2/x', headers={'Authorization': 'Bearer t'})
        away = handler.redirect_request(source, None, 307, '', {}, 'https://blobs.example.org/x')
        self.assertFalse(away.has_header('Authorization'))
        near = handler.redirect_request(source, None, 307, '', {}, 'https://ghcr.io/v2/y')
        self.assertTrue(near.has_header('Authorization'))


class RulesTest(unittest.TestCase):
    def clean(self, pkg, **kw):
        registry = Registry(**{ROCKY: pkg})
        code, out, _ = delete(registry, **kw)
        self.assertEqual(code, 0, out)
        return registry, out

    def test_superseded_index_and_children_of_tagged_index(self):
        pkg, old, current = standard()
        self.clean(pkg)
        self.assertEqual(pkg.names(), set(current))

    def test_shared_child(self):
        pkg = Pkg()
        shared, arm_old, arm_new = pkg.image('amd64'), pkg.image('arm64'), pkg.image('arm64')
        old = pkg.index(shared, arm_old)
        new = pkg.index(shared, arm_new, tags=('testing',))
        self.clean(pkg)
        self.assertEqual(pkg.names(), {new, shared, arm_new})

    def test_orphans(self):
        pkg = Pkg()
        pkg.image('amd64')
        young = pkg.image('arm64', age=YOUNG)
        self.clean(pkg)
        self.assertEqual(pkg.names(), {young})

    def test_young_index_keeps_old_children(self):
        pkg = Pkg()
        amd, arm = pkg.image('amd64'), pkg.image('arm64')
        pkg.index(amd, arm, age=YOUNG)
        registry, out = self.clean(pkg)
        self.assertEqual(registry.deletes(), [])
        self.assertEqual(out.count('deletable from 2027-02-06'), 3, out)

    def test_age_boundary(self):
        seconds = 1 / 86400
        pkg = Pkg()
        young = pkg.image('amd64', age=7 - seconds)
        pkg.image('arm64', age=7)
        updated = pkg.image('amd64')
        pkg.version(updated)['updated_at'] = pkg.version(young)['created_at']
        self.clean(pkg)
        self.assertEqual(pkg.names(), {young, updated})

    def test_tagged_base_images(self):
        pkg = Pkg(docker=True)
        amd = pkg.image('amd64', tags=('2026.12.1-amd64',))
        arm = pkg.image('arm64', tags=('2026.12.1-arm64',))
        pkg.index(amd, arm, tags=('2026.12.1', 'latest'))
        registry = Registry(**{n: Pkg(docker=True) for n in cleanup.PACKAGES['base']})
        registry.packages[cleanup.PACKAGES['base'][0]] = pkg
        code, out, _ = delete(registry, family='base')
        self.assertEqual((code, registry.deletes(), len(pkg.versions)), (0, [], 3), out)

    def test_missing_child_in_a_candidate_index(self):
        pkg, old, current = standard()
        pkg.drop(old[1])
        self.clean(pkg)
        self.assertEqual(pkg.names(), set(current))


class FailClosedTest(unittest.TestCase):
    def refused(self, build, message):
        pkg, _, _ = standard()
        build(pkg)
        other, _, _ = standard()
        registry = Registry(**{ROCKY: pkg, DEBIAN: other})
        before = pkg.names()
        code, out, _ = delete(registry)
        self.assertEqual(code, 1, out)
        self.assertIn(message, out)
        self.assertEqual(pkg.names(), before)
        self.assertEqual(len(other.versions), 3, out)

    def test_missing_child_in_retained_indexes(self):
        for tags, age in ((('x',), OLD), ((), YOUNG)):
            def build(pkg, tags=tags, age=age):
                _, amd, _ = pkg.pair(tags=tags, age=age)
                pkg.drop(amd)
            self.refused(build, 'not a version of the package')

    def test_unknown_media_type_and_schema(self):
        self.refused(lambda p: p.add({'schemaVersion': 2, 'mediaType': 'application/x'}), 'unknown manifest type')
        self.refused(lambda p: p.add({'schemaVersion': 1, 'mediaType': OCI_IMAGE}), 'unknown manifest schema')

    def test_subject_and_artifact_type(self):
        for key in ('subject', 'artifactType'):
            self.refused(lambda p, key=key: p.image('amd64', **{key: 'x'}), 'referrer or artifact')

    def test_referrer_style_tag(self):
        self.refused(lambda p: p.image('amd64', tags=('sha256-' + 'a' * 64,)), 'referrer-style')

    def indexes(self, change, message):
        def build(pkg):
            amd, arm = pkg.image('amd64'), pkg.image('arm64')
            entries = [pkg.child(amd, 'amd64'), pkg.child(arm, 'arm64')]
            change(pkg, entries)
            pkg.index(amd, arm, entries=entries)
        self.refused(build, message)

    def test_nested_index(self):
        def change(pkg, entries):
            nested, _, _ = pkg.pair()
            entries[0] = {**entries[0], 'mediaType': OCI_INDEX, 'digest': nested}
        self.indexes(change, 'unexpected child type')

        def disguised(pkg, entries):
            nested, _, _ = pkg.pair()
            entries[0] = pkg.child(nested, 'amd64')
        self.indexes(disguised, 'differs from its descriptor')

    def test_platforms(self):
        self.indexes(lambda p, e: e[0]['platform'].update(architecture='s390x'), 'unexpected platform')
        self.indexes(lambda p, e: e[0]['platform'].update(os='unknown'), 'unexpected platform')
        self.indexes(lambda p, e: e.pop(), 'exactly one amd64 and one arm64')
        self.indexes(lambda p, e: e.append(e[0]), 'exactly one amd64 and one arm64')
        self.indexes(lambda p, e: e[1].update(digest=e[0]['digest']), 'exactly one amd64 and one arm64')

    def test_annotated_child_and_descriptor_size(self):
        self.indexes(lambda p, e: e[0].update(annotations={'vnd.docker.reference.type': 'attestation-manifest'}), 'annotated child')
        self.indexes(lambda p, e: e[0].update(size=1), 'differs from its descriptor')
        self.indexes(lambda p, e: e[0].pop('size'), 'malformed descriptor')

    def test_config(self):
        self.refused(lambda p: p.image('amd64', content={'os': 'windows', 'architecture': 'amd64'}), 'unexpected image platform')

        def wrong_arch(pkg):
            amd = pkg.image('amd64', content={'os': 'linux', 'architecture': 'arm64'})
            pkg.index(amd, pkg.image('arm64'))
        self.refused(wrong_arch, 'is not a amd64 image')

        def wrong_size(pkg):
            blob = encode({'os': 'linux', 'architecture': 'amd64'})
            pkg.blobs[sha(blob)] = blob
            pkg.image('amd64', **{'config': {'mediaType': OCI_CONFIG, 'digest': sha(blob), 'size': 1}})
        self.refused(wrong_size, 'config size mismatch')

        def wrong_digest(pkg):
            pkg.blobs[sha(b'a')] = b'b'
            pkg.image('amd64', **{'config': {'mediaType': OCI_CONFIG, 'digest': sha(b'a'), 'size': 1}})
        self.refused(wrong_digest, 'does not match its digest')

    def test_layers(self):
        for layers in ([], None, [{'digest': 'x'}]):
            self.refused(lambda p, layers=layers: p.image('amd64', layers=layers), 'rocky')


class ReportTest(unittest.TestCase):
    def test_dry_run_lists_every_untagged_version_once(self):
        pkg, old, current = standard()
        fresh = pkg.image('amd64', age=YOUNG)
        registry = Registry(**{ROCKY: pkg})
        code, out, summary = run(registry)
        self.assertEqual((code, registry.deletes()), (0, []), out)
        report = summary.split(f'## {DEBIAN}')[0]
        sections = report.split('### ')
        deletable, waiting, protected = sections[1], sections[2], sections[3]
        for digest in old:
            self.assertIn(digest, deletable)
        self.assertIn(fresh, waiting)
        for digest in current[1:]:
            self.assertIn(digest, protected)
        self.assertEqual(protected.count('protected by latest, testing'), 2)
        for digest in (*old, fresh, *current[1:]):
            self.assertEqual(report.count(f'- {digest}'), 1, digest)
        self.assertNotIn(f'- {current[0]}', report)
        for text in ('amd64, 30 days old', 'index, 30 days old', 'referenced only by deletable indexes', 'Dry run'):
            self.assertIn(text, report)


class DeletionTest(unittest.TestCase):
    def setUp(self):
        self.pkg, self.old, self.current = standard()
        self.registry = Registry(**{ROCKY: self.pkg})

    def ident(self, digest):
        return self.pkg.version(digest)['id']

    def test_index_first(self):
        first = self.ident(self.old[0])
        code, out, _ = delete(self.registry)
        self.assertEqual(code, 0, out)
        self.assertTrue(self.registry.deletes()[0].endswith(f'/versions/{first}'))
        self.assertEqual(len(self.registry.deletes()), 3)

    def after_report(self, action):
        """Run action once, at the first listing of the first re-check."""
        count = []

        def hook(method, url):
            if 'rocky/versions?' in url:
                count.append(url)
                if len(count) == 3:
                    action()
        self.registry.hook = hook
        return delete(self.registry)

    def test_candidate_tagged_before_deletion(self):
        code, out, _ = self.after_report(lambda: self.pkg.tag(self.old[0], 'rollback'))
        self.assertEqual((code, self.registry.deletes()), (0, []), out)
        self.assertIn('no longer deletable', out)

    def test_candidate_referenced_by_a_new_index(self):
        added = []
        code, out, _ = self.after_report(lambda: added.append(self.pkg.index(self.old[1], self.old[2], tags=('new',), annotations={'n': '2'})))
        self.assertEqual(code, 0, out)
        self.assertEqual(len(self.registry.deletes()), 1, out)  # only the old index
        self.assertTrue({added[0], self.old[1], self.old[2]} <= self.pkg.names())

    def test_version_vanishes_unexplained(self):
        code, out, _ = self.after_report(lambda: self.pkg.drop(self.old[2]))
        self.assertEqual((code, self.registry.deletes()), (1, []), out)
        self.assertIn('vanished', out)

    def test_recheck_fails_after_a_deletion(self):
        def hook(method, url):
            if self.registry.deletes() and method == 'GET' and 'rocky/tags' in url:
                return 500, {}, b''
        self.registry.hook = hook
        code, out, summary = delete(self.registry)
        self.assertEqual((code, len(self.registry.deletes())), (1, 1), out)
        self.assertIn(f'- deleted {self.old[0]}', summary)
        self.assertIn('nothing further deleted', summary)

    def test_refused_delete_stops_the_package(self):
        for status in (403, 500, 404):
            self.setUp()
            self.registry.hook = lambda m, u, s=status: (s, {}, b'') if m == 'DELETE' else None
            code, out, _ = delete(self.registry)
            self.assertEqual((code, len(self.registry.deletes()), len(self.pkg.versions)), (1, 1, 6), out)

    def test_already_gone(self):
        first = self.ident(self.old[0])

        def hook(method, url):
            if method == 'DELETE' and url.endswith(f'/versions/{first}'):
                self.pkg.drop(self.old[0])
                return 404, {}, b''
        self.registry.hook = hook
        code, out, _ = delete(self.registry)
        self.assertEqual(code, 0, out)
        self.assertIn('already gone', out)
        self.assertEqual(self.pkg.names(), set(self.current))

    def test_rerun_after_partial_run_then_nothing_to_do(self):
        self.pkg.drop(self.old[0])  # index deleted, children left behind
        code, out, _ = delete(self.registry)
        self.assertEqual(code, 0, out)
        self.assertEqual(self.pkg.names(), set(self.current))
        self.registry.log.clear()
        code, out, _ = delete(self.registry)
        self.assertEqual((code, self.registry.deletes()), (0, []), out)


class GuardTest(unittest.TestCase):
    def test_delete_only_in_the_cleanup_workflow_on_master(self):
        for env in ({},
                    {**ALLOWED, 'GITHUB_ACTIONS': ''},
                    {**ALLOWED, 'GITHUB_WORKFLOW_REF': 'o/r/.github/workflows/publish.yml@refs/heads/master'},
                    {**ALLOWED, 'GITHUB_REF': 'refs/heads/topic'},
                    {**ALLOWED, 'GITHUB_REF': 'refs/tags/v5.80'}):
            pkg, _, _ = standard()
            registry = Registry(**{ROCKY: pkg})
            code, out, _ = run(registry, '--delete', env=env)
            self.assertEqual((code, registry.log), (1, []), env)
            self.assertIn('only allowed', out)


class WorkflowTest(unittest.TestCase):
    def setUp(self):
        self.text = (WORKFLOWS / 'registry-cleanup.yml').read_text()
        jobs = self.text.split('\njobs:\n')[1]
        self.omd, self.base = jobs.split('\n  base:\n')

    def group(self, text):
        return [line.split('group:')[1].strip() for line in text.splitlines() if line.strip().startswith('group:')]

    def test_each_family_shares_its_publication_queue(self):
        for name in ('publish.yml', 'release.yml'):
            self.assertEqual(self.group((WORKFLOWS / name).read_text()), self.group(self.omd), name)
        self.assertEqual(self.group((WORKFLOWS / 'base-release.yml').read_text()), self.group(self.base))
        for job, family in ((self.omd, 'omd'), (self.base, 'base')):
            for text in ('queue: max', 'cancel-in-progress: false', 'packages: write', f'--family {family}'):
                self.assertIn(text, job)
        self.assertNotIn('needs:', self.text)

    def test_dry_run_is_the_default(self):
        self.assertIn('workflow_dispatch:', self.text)
        self.assertIn('default: false', self.text)
        self.assertNotIn('schedule:', self.text)  # added after live verification


if __name__ == '__main__':
    unittest.main()
