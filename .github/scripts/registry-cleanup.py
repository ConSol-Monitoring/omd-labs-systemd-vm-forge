#!/usr/bin/env python3
"""Delete garbage image versions from this repository's GHCR packages.

Garbage is an untagged version that nothing retained references and that is
older than MIN_AGE. Anything unexpected keeps every version of that package.

In:  GH_TOKEN (packages API and registry), GH_ACTOR; GITHUB_STEP_SUMMARY.
Use: registry-cleanup.py --family omd|base [--delete]
"""
import argparse
import base64
import datetime
import hashlib
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

ORG = 'ConSol-Monitoring'
REPOSITORY = 'omd-labs-systemd-vm-forge'
PACKAGES = {
    'omd': ('omd-labs-systemd-vm-rocky', 'omd-labs-systemd-vm-debian'),
    'base': ('omd-labs-systemd-vm-base-rocky', 'omd-labs-systemd-vm-base-debian'),
}
API = 'https://api.github.com'
REGISTRY = 'https://ghcr.io'
MIN_AGE = datetime.timedelta(days=7)

INDEX_TYPES = ('application/vnd.oci.image.index.v1+json',
               'application/vnd.docker.distribution.manifest.list.v2+json')
IMAGE_TYPES = ('application/vnd.oci.image.manifest.v1+json',
               'application/vnd.docker.distribution.manifest.v2+json')
CONFIG_TYPES = ('application/vnd.oci.image.config.v1+json',
                'application/vnd.docker.container.image.v1+json')
ARCHITECTURES = ('amd64', 'arm64')
DIGEST = re.compile(r'sha256:[0-9a-f]{64}')


class Refuse(Exception):
    """The package cannot be judged safely; delete nothing (further)."""


def require(condition, message):
    if not condition:
        raise Refuse(message)


class DropAuthOnRedirect(urllib.request.HTTPRedirectHandler):
    """Blob downloads redirect to another host, which must not see the token."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        new = super().redirect_request(req, fp, code, msg, headers, newurl)
        if new is not None and urllib.parse.urlsplit(newurl).netloc != urllib.parse.urlsplit(req.full_url).netloc:
            new.remove_header('Authorization')
        return new


def http(method, url, headers):
    """Return (status, lower-cased headers, body)."""
    opener = urllib.request.build_opener(DropAuthOnRedirect)
    request = urllib.request.Request(url, headers=headers, method=method)
    try:
        with opener.open(request, timeout=60) as response:
            return response.status, {k.lower(): v for k, v in response.headers.items()}, response.read()
    except urllib.error.HTTPError as error:
        return error.code, {k.lower(): v for k, v in error.headers.items()}, error.read()


def request(method, url, headers):
    try:
        return http(method, url, headers)
    except Exception as error:
        raise Refuse(f'{method} {url} failed: {error}') from error


def get(url, headers):
    status, response_headers, body = request('GET', url, headers)
    require(status == 200, f'GET {url} returned HTTP {status}')
    return response_headers, body


def parse(body, what):
    try:
        return json.loads(body)
    except ValueError as error:
        raise Refuse(f'{what} is not valid JSON') from error


def pages(url, headers):
    """Yield every page of a listing, following Link rel="next"."""
    seen = set()
    host = urllib.parse.urlsplit(url)[:2]
    while url:
        require(url not in seen, f'listing repeats page {url}')
        require(urllib.parse.urlsplit(url)[:2] == host, f'listing continues on another host: {url}')
        seen.add(url)
        response_headers, body = get(url, headers)
        yield parse(body, url)
        following = re.search(r'<([^>]*)>\s*;\s*rel="next"', response_headers.get('link', ''))
        require(following or 'rel="next"' not in response_headers.get('link', ''), f'unreadable Link header on {url}')
        url = urllib.parse.urljoin(url, following.group(1)) if following else None


def timestamp(value):
    try:
        return datetime.datetime.strptime(value, '%Y-%m-%dT%H:%M:%SZ').replace(tzinfo=datetime.timezone.utc)
    except (TypeError, ValueError) as error:
        raise Refuse(f'unreadable timestamp {value!r}') from error


class Package:
    def __init__(self, name, token, actor, now):
        self.name = name
        self.now = now
        encoded = urllib.parse.quote(f'{REPOSITORY}/{name}', safe='')
        self.api = f'{API}/orgs/{ORG}/packages/container/{encoded}'
        self.api_headers = {'Authorization': 'Bearer ' + token, 'Accept': 'application/vnd.github+json',
                            'X-GitHub-Api-Version': '2022-11-28', 'User-Agent': 'registry-cleanup'}
        self.repository = f'{ORG.lower()}/{REPOSITORY}/{name}'
        self.token = token
        self.actor = actor
        self.registry_headers = None
        self.manifests = {}  # digest -> validated manifest; content never changes

    # --- reading -----------------------------------------------------------

    def login(self):
        query = urllib.parse.urlencode({'service': 'ghcr.io', 'scope': f'repository:{self.repository}:pull'})
        basic = base64.b64encode(f'{self.actor}:{self.token}'.encode()).decode()
        _, body = get(f'{REGISTRY}/token?{query}', {'Authorization': 'Basic ' + basic, 'User-Agent': 'registry-cleanup'})
        answer = parse(body, 'registry token')
        require(isinstance(answer, dict) and isinstance(answer.get('token'), str), 'registry issued no token')
        self.registry_headers = {'Authorization': 'Bearer ' + answer['token'],
                                 'Accept': ','.join(INDEX_TYPES + IMAGE_TYPES), 'User-Agent': 'registry-cleanup'}

    def versions(self):
        """Active versions as {id: version}."""
        found, names = {}, set()
        for page in pages(f'{self.api}/versions?per_page=100', self.api_headers):
            require(isinstance(page, list), 'version listing is not a list')
            for entry in page:
                try:
                    version = {'id': entry['id'], 'name': entry['name'],
                               'tags': tuple(sorted(entry['metadata']['container']['tags'])),
                               'created': entry['created_at'], 'updated': entry['updated_at']}
                except (KeyError, TypeError) as error:
                    raise Refuse(f'malformed version entry: {entry!r}') from error
                require(isinstance(version['id'], int), f'malformed version id: {version["id"]!r}')
                require(isinstance(version['name'], str) and DIGEST.fullmatch(version['name']),
                        f'version name is not a digest: {version["name"]!r}')
                require(version['id'] not in found and version['name'] not in names,
                        f'version listed twice: {version["name"]}')
                found[version['id']] = version
                names.add(version['name'])
        return found

    def tags(self):
        """Registry tags as {tag: digest}."""
        names = []
        for page in pages(f'{REGISTRY}/v2/{self.repository}/tags/list?n=100', self.registry_headers):
            require(isinstance(page, dict) and isinstance(page.get('tags'), list), 'malformed tag listing')
            names.extend(page['tags'])
        require(all(isinstance(n, str) for n in names), 'malformed tag name')
        require(len(set(names)) == len(names), 'tag listed twice')
        resolved = {}
        for tag in names:
            _, body = get(f'{REGISTRY}/v2/{self.repository}/manifests/{urllib.parse.quote(tag, safe="")}',
                          self.registry_headers)
            resolved[tag] = 'sha256:' + hashlib.sha256(body).hexdigest()
        return resolved

    def inventory(self):
        """One reading of versions and tags, which must agree with each other."""
        versions, tags = self.versions(), self.tags()
        listed = [(tag, v['name']) for v in versions.values() for tag in v['tags']]
        require(len(listed) == len(set(listed)) and sorted(listed) == sorted(tags.items()),
                'registry tags disagree with the version listing: '
                f'{sorted(set(listed) ^ set(tags.items()))}')
        reserved = [t for t in tags if t.startswith('sha256-')]
        require(not reserved, f'referrer-style tags are not supported: {reserved}')
        return versions, tags

    def version_count(self):
        _, body = get(self.api, self.api_headers)
        answer = parse(body, 'package')
        require(isinstance(answer, dict) and isinstance(answer.get('version_count'), int),
                'package has no version count')
        return answer['version_count']

    def stable_inventory(self):
        first = (self.inventory(), self.version_count())
        second = (self.inventory(), self.version_count())
        require(first == second, 'two successive readings differ')
        (versions, tags), count = second
        require(count == len(versions), f'package reports {count} versions, the listing holds {len(versions)}')
        return versions, tags

    # --- manifests ---------------------------------------------------------

    def blob(self, kind, digest):
        _, body = get(f'{REGISTRY}/v2/{self.repository}/{kind}/{digest}', self.registry_headers)
        require('sha256:' + hashlib.sha256(body).hexdigest() == digest, f'content of {digest} does not match its digest')
        return body

    @staticmethod
    def descriptor(value, what):
        require(isinstance(value, dict) and isinstance(value.get('mediaType'), str)
                and isinstance(value.get('digest'), str) and DIGEST.fullmatch(value['digest'])
                and type(value.get('size')) is int and value['size'] >= 0, f'{what}: malformed descriptor')
        return value

    def manifest(self, digest):
        if digest in self.manifests:
            return self.manifests[digest]
        body = self.blob('manifests', digest)
        doc = parse(body, digest)
        require(isinstance(doc, dict) and doc.get('schemaVersion') == 2, f'{digest}: unknown manifest schema')
        require('subject' not in doc and 'artifactType' not in doc, f'{digest}: referrer or artifact manifest')
        media_type = doc.get('mediaType')
        record = {'type': media_type, 'size': len(body)}
        if media_type in INDEX_TYPES:
            record['children'] = self.index_children(digest, doc)
        elif media_type in IMAGE_TYPES:
            record['arch'] = self.image_architecture(digest, doc)
        else:
            raise Refuse(f'{digest}: unknown manifest type {media_type!r}')
        self.manifests[digest] = record
        return record

    def index_children(self, digest, doc):
        entries = doc.get('manifests')
        require(isinstance(entries, list), f'{digest}: index without manifests')
        children = []
        for entry in entries:
            self.descriptor(entry, digest)
            require(entry['mediaType'] in IMAGE_TYPES, f'{digest}: unexpected child type {entry["mediaType"]!r}')
            require('annotations' not in entry and 'artifactType' not in entry, f'{digest}: annotated child')
            platform = entry.get('platform')
            require(isinstance(platform, dict) and platform.get('os') == 'linux'
                    and platform.get('architecture') in ARCHITECTURES, f'{digest}: unexpected platform {platform!r}')
            children.append({'digest': entry['digest'], 'type': entry['mediaType'], 'size': entry['size'],
                             'arch': platform['architecture']})
        require(sorted(c['arch'] for c in children) == list(ARCHITECTURES)
                and len({c['digest'] for c in children}) == len(children),
                f'{digest}: index must hold exactly one amd64 and one arm64 image')
        return children

    def image_architecture(self, digest, doc):
        config = self.descriptor(doc.get('config'), digest)
        require(config['mediaType'] in CONFIG_TYPES, f'{digest}: unexpected config type {config["mediaType"]!r}')
        layers = doc.get('layers')
        require(isinstance(layers, list) and layers, f'{digest}: image without layers')
        for layer in layers:
            self.descriptor(layer, digest)
        body = self.blob('blobs', config['digest'])
        require(len(body) == config['size'], f'{digest}: config size mismatch')
        content = parse(body, config['digest'])
        require(isinstance(content, dict) and content.get('os') == 'linux'
                and content.get('architecture') in ARCHITECTURES, f'{digest}: unexpected image platform')
        return content['architecture']

    # --- judging -----------------------------------------------------------

    def evaluate(self, versions):
        """Sort every untagged version into protected, waiting or candidate."""
        by_digest = {v['name']: v for v in versions.values()}
        records = {digest: self.manifest(digest) for digest in sorted(by_digest)}
        for digest, record in records.items():
            for child in record.get('children', ()):
                actual = records.get(child['digest'])
                if actual is None:
                    continue
                require((actual['type'], actual['size']) == (child['type'], child['size']),
                        f'{digest}: child {child["digest"]} differs from its descriptor')
                require(actual.get('arch') == child['arch'],
                        f'{digest}: child {child["digest"]} is not a {child["arch"]} image')

        def closure(root, why):
            for child in records[root].get('children', ()):
                require(child['digest'] in by_digest,
                        f'{why} index {root} references {child["digest"]}, which is not a version of the package')
                yield child['digest']  # children are images, so one level is all

        protected, waiting = {}, {}
        for digest, version in by_digest.items():
            if version['tags']:
                for member in (digest, *closure(digest, 'tagged')):
                    protected.setdefault(member, set()).update(version['tags'])
        for digest, version in by_digest.items():
            eligible = max(timestamp(version['created']), timestamp(version['updated'])) + MIN_AGE
            if not version['tags'] and self.now < eligible:
                for member in (digest, *closure(digest, 'retained')):
                    waiting[member] = max(eligible, waiting.get(member, eligible))
        untagged = {d for d, v in by_digest.items() if not v['tags']}
        candidates = sorted(untagged - set(protected) - set(waiting),
                            key=lambda d: ('children' not in records[d], by_digest[d]['created'], d))
        return {
            'protected': {d: sorted(protected[d]) for d in sorted(untagged & set(protected))},
            'waiting': {d: waiting[d] for d in sorted(untagged & set(waiting) - set(protected))},
            'candidates': [by_digest[d] for d in candidates],
            'versions': by_digest,
        }

    def describe(self, version):
        record = self.manifests[version['name']]
        kind = 'index' if 'children' in record else record['arch']
        age = (self.now - timestamp(version['created'])).days
        return f'{version["name"]} {kind}, {age} days old, id {version["id"]}'

    def report(self, plan):
        lines = [f'## {self.name}', f'{len(plan["versions"])} versions', '', '### Deletable']
        referenced = {c['digest'] for d in plan['versions'] for c in self.manifests[d].get('children', ())}
        for version in plan['candidates']:
            if 'children' in self.manifests[version['name']]:
                reason = 'untagged index, referenced by nothing retained'
            elif version['name'] in referenced:
                reason = 'referenced only by deletable indexes'
            else:
                reason = 'referenced by no index'
            lines.append(f'- {self.describe(version)}: {reason}')
        lines += ['', '### Unreferenced by tags, retained for age']
        lines += [f'- {self.describe(plan["versions"][d])}: deletable from {when:%Y-%m-%d %H:%M}Z'
                  for d, when in plan['waiting'].items()]
        lines += ['', '### Untagged, protected by a tag']
        lines += [f'- {self.describe(plan["versions"][d])}: protected by {", ".join(tags)}'
                  for d, tags in plan['protected'].items()]
        return lines

    # --- deleting ----------------------------------------------------------

    def delete(self, candidates, known, say):
        known = set(known)
        deleted = set()
        for candidate in candidates:
            versions, _ = self.inventory()
            vanished = known - set(versions) - deleted
            require(not vanished, f'versions vanished that this run did not delete: {sorted(vanished)}')
            known |= set(versions)
            current = self.evaluate(versions)['candidates']
            if (candidate['id'], candidate['name']) not in {(v['id'], v['name']) for v in current}:
                say(f'- kept {candidate["name"]}: no longer deletable')
                continue
            url = f'{self.api}/versions/{candidate["id"]}'
            status, _, _ = request('DELETE', url, self.api_headers)
            if status == 404:
                require(candidate['id'] not in self.versions(),
                        f'DELETE {url} returned HTTP 404 but the version is still listed (missing permission?)')
                say(f'- already gone: {candidate["name"]}')
            else:
                require(status == 204, f'DELETE {url} returned HTTP {status}')
                say(f'- deleted {candidate["name"]} (id {candidate["id"]})')
            deleted.add(candidate['id'])

    def run(self, delete, say):
        self.login()
        versions, _ = self.stable_inventory()
        plan = self.evaluate(versions)
        for line in self.report(plan):
            say(line)
        say('')
        if delete:
            say('### Deletion')
            self.delete(plan['candidates'], versions, say)
        else:
            say('Dry run: nothing deleted.')


def check_delete_allowed(env):
    """Deletion is only safe inside the queues of registry-cleanup.yml."""
    require(env.get('GITHUB_ACTIONS') == 'true'
            and '/.github/workflows/registry-cleanup.yml@' in env.get('GITHUB_WORKFLOW_REF', '')
            and env.get('GITHUB_REF') == 'refs/heads/master',
            '--delete is only allowed in registry-cleanup.yml on the master branch')


def main(argv=None, now=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--family', required=True, choices=sorted(PACKAGES))
    parser.add_argument('--delete', action='store_true', help='delete; without it only report')
    args = parser.parse_args(argv)

    summary = os.environ.get('GITHUB_STEP_SUMMARY')

    def say(line):
        print(line, flush=True)
        if summary:
            with open(summary, 'a', encoding='utf-8') as output:
                output.write(line + '\n')

    try:
        if args.delete:
            check_delete_allowed(os.environ)
        token = os.environ.get('GH_TOKEN')
        require(token, 'GH_TOKEN is not set')
    except Refuse as error:
        print(f'::error::{error}', file=sys.stderr)
        return 1

    failed = []
    for name in PACKAGES[args.family]:
        package = Package(name, token, os.environ.get('GH_ACTOR') or 'token',
                          now or datetime.datetime.now(datetime.timezone.utc))
        try:
            package.run(args.delete, say)
        except Exception as error:  # one package must not stop the others
            failed.append(name)
            say(f'**{name}: stopped, nothing further deleted: {error}**')
            print(f'::error::{name}: {error}', file=sys.stderr)
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
