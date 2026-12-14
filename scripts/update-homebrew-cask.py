#!/usr/bin/env python3
"""Synchronize the Homebrew cask in gsamat/homebrew-tap with a macOS release."""

import argparse
import base64
import json
import re
import subprocess
import sys
from pathlib import Path

DEFAULT_TAP = 'gsamat/homebrew-tap'
DEFAULT_PATH = 'Casks/amanu.rb'
VERSION_RE = re.compile(r'^\d+\.\d+\.\d+$')
SHA256_RE = re.compile(r'^[0-9a-f]{64}$')
CASK_VERSION_LINE = re.compile(r'^([ \t]*version\s+")[^"]+(")$', re.MULTILINE)
CASK_SHA256_LINE = re.compile(r'^([ \t]*sha256\s+")[^"]+(")$', re.MULTILINE)


def updated_cask(source: str, version: str, sha256: str) -> str:
    if not VERSION_RE.fullmatch(version):
        raise ValueError(f'Invalid release version: {version!r}')
    normalized_sha = sha256.strip().lower()
    if not SHA256_RE.fullmatch(normalized_sha):
        raise ValueError(f'Invalid SHA-256 checksum: {sha256!r}')

    updated, version_count = CASK_VERSION_LINE.subn(
        lambda match: f'{match[1]}{version}{match[2]}',
        source,
    )
    if version_count != 1:
        raise ValueError(f'Expected exactly one version line in cask, found {version_count}')

    updated, sha_count = CASK_SHA256_LINE.subn(
        lambda match: f'{match[1]}{normalized_sha}{match[2]}',
        updated,
    )
    if sha_count != 1:
        raise ValueError(f'Expected exactly one sha256 line in cask, found {sha_count}')

    return updated


def fetch_remote_cask(tap: str, path: str) -> tuple[str, str]:
    response = subprocess.run(
        ['gh', 'api', f'repos/{tap}/contents/{path}'],
        check=True,
        capture_output=True,
        text=True,
    )
    payload = json.loads(response.stdout)
    content = base64.b64decode(payload['content']).decode('utf-8')
    return content, payload['sha']


def write_remote_cask(tap: str, path: str, content: str, blob_sha: str, version: str) -> None:
    body = {
        'message': f'Update Amanu cask to {version}',
        'content': base64.b64encode(content.encode('utf-8')).decode('ascii'),
        'sha': blob_sha,
    }
    subprocess.run(
        ['gh', 'api', '-X', 'PUT', f'repos/{tap}/contents/{path}', '--input', '-'],
        input=json.dumps(body),
        check=True,
        capture_output=True,
        text=True,
    )


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--version', required=True, help='Release version (e.g. 0.6.7)')
    parser.add_argument('--sha256', required=True, help='SHA-256 hex digest of the macOS DMG')
    parser.add_argument('--tap', default=DEFAULT_TAP, help='GitHub Homebrew tap repository')
    parser.add_argument('--path', default=DEFAULT_PATH, help='Cask path inside the tap repository')
    parser.add_argument('--cask-file', type=Path, help='Use a local cask file instead of GitHub API')
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--write', action='store_true', help='Update the cask if out of date')
    mode.add_argument('--check', action='store_true', help='Fail if the cask does not match')
    args = parser.parse_args()

    if args.cask_file:
        source = args.cask_file.read_text(encoding='utf-8')
        blob_sha = None
    else:
        source, blob_sha = fetch_remote_cask(args.tap, args.path)

    updated = updated_cask(source, args.version, args.sha256)

    if args.check:
        if source != updated:
            raise ValueError(
                f'Homebrew cask {args.tap}/{args.path} is out of date '
                f'(expected version {args.version}, sha256 {args.sha256.lower()}).'
            )
        print(f'Homebrew cask {args.tap}/{args.path} matches {args.version}')
        return

    if source == updated:
        print(f'Homebrew cask {args.tap}/{args.path} already at {args.version}')
        return

    if args.cask_file:
        args.cask_file.write_text(updated, encoding='utf-8')
    else:
        assert blob_sha is not None
        write_remote_cask(args.tap, args.path, updated, blob_sha, args.version)
    print(f'Updated Homebrew cask {args.tap}/{args.path} to {args.version}')


if __name__ == '__main__':
    try:
        main()
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as error:
        if isinstance(error, subprocess.CalledProcessError) and error.stderr:
            print(error.stderr.strip(), file=sys.stderr)
        else:
            print(error, file=sys.stderr)
        sys.exit(1)
