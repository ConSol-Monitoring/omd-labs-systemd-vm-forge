#!/usr/bin/env python3
"""Fail closed before writing a dated base release."""
import json
import os
import re
import sys
import urllib.error
import urllib.request

TOKEN = os.environ['TOKEN']
RELEASE = os.environ['RELEASE']
ROOT = 'https://ghcr.io/v2/consol-monitoring/omd-labs-systemd-vm-forge/'
ACCEPT = ','.join(('application/vnd.oci.image.index.v1+json', 'application/vnd.docker.distribution.manifest.list.v2+json', 'application/vnd.oci.image.manifest.v1+json', 'application/vnd.docker.distribution.manifest.v2+json'))


def get(path):
    request = urllib.request.Request(ROOT + path, headers={'Authorization': 'Bearer ' + TOKEN, 'Accept': ACCEPT})
    try:
        with urllib.request.urlopen(request) as response:
            return json.load(response)
    except urllib.error.HTTPError as error:
        if error.code == 404:
            return None
        raise


def version(value):
    if not re.fullmatch(r'[0-9]{4}\.(0[1-9]|1[0-2])\.[1-9][0-9]*', value or '') or int(value[:4]) == 0:
        raise ValueError('missing or invalid release identity: ' + repr(value))
    return tuple(map(int, value.split('.')))


def latest_version(image):
    index = get(image + '/manifests/latest')
    if index is None:
        return None
    digest = next((entry['digest'] for entry in index.get('manifests', []) if entry.get('platform', {}).get('architecture') == 'amd64' and entry.get('platform', {}).get('os') == 'linux'), None)
    if not digest:
        raise ValueError(image + ':latest has no linux/amd64 manifest')
    manifest = get(image + '/manifests/' + digest)
    if not manifest or not manifest.get('config', {}).get('digest'):
        raise ValueError(image + ':latest has no config descriptor')
    config = get(image + '/blobs/' + manifest['config']['digest'])
    if not config:
        raise ValueError(image + ':latest config is missing')
    return version(config.get('config', {}).get('Labels', {}).get('org.opencontainers.image.version'))


def main():
    candidate = version(RELEASE)
    states = []
    outputs = {}
    for distro in ('rocky', 'debian'):
        image = 'omd-labs-systemd-vm-base-' + distro
        for suffix in ('-amd64', '-arm64', ''):
            states.append(get(image + '/manifests/' + RELEASE + suffix) is not None)
        current = latest_version(image)
        outputs['promote_' + distro] = current is None or candidate > current
    if any(states) and not all(states):
        raise ValueError('partial base release exists; manually resolve registry artifacts before retrying')
    outputs['publish'] = not all(states)
    with open(os.environ['GITHUB_OUTPUT'], 'a', encoding='utf-8') as output:
        for key, value in outputs.items():
            print(f'{key}={str(value).lower()}', file=output)
    if all(states):
        print('Complete base release already exists; no artifacts will be overwritten.')


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        print(f'::error::Base release guard failed: {error}', file=sys.stderr)
        sys.exit(1)
