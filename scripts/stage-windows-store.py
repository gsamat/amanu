#!/usr/bin/env python3
"""Stage a CI-validated Amanu installer without replacing any published file."""
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile


def run(*args):
    subprocess.run(args, check=True)


def sha256(path):
    with path.open('rb') as stream:
        digest = hashlib.sha256()
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(block)
        return digest.hexdigest()


def stage(run_id, version):
    if not re.fullmatch('[0-9]+', run_id) or not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', version):
        raise ValueError('Expected numeric Actions run ID and x.y.z version')
    repo = 'gsamat/amanu'
    info = json.loads(subprocess.check_output(['gh', 'api', f'repos/{repo}/actions/runs/{run_id}']))
    if (info['path'] != '.github/workflows/windows-beta.yml' or info['conclusion'] != 'success'
            or info['event'] != 'workflow_dispatch' or info['head_repository']['full_name'] != repo):
        raise ValueError('Expected a successful Windows release workflow from this repository')
    with tempfile.TemporaryDirectory() as tmp:
        run('gh', 'run', 'download', run_id, '-R', repo, '-n', f'Amanu-Store-{version}-x64', '-D', tmp)
        report = json.loads((Path(tmp) / 'quiet-install.json').read_text(encoding='utf-8-sig'))
        path = Path(tmp) / f'Amanu-{version}-Setup.exe'
        digest = sha256(path)
        if (report['InstallerSha256'].lower() != digest or report['Version'].split('+')[0] != version
                or report['AutoLaunch'] or not report['InstallerNetworkBlocked']
                or any(report[k]['ExitCode'] != 0 or report[k]['VisibleWindows'] for k in ('Install', 'Uninstall'))):
            raise ValueError('Store report does not match the installer or silent setup failed')
        directory = f'/var/www/amanu/downloads/windows-store/{version}'
        url = f'https://amanu.me/downloads/windows-store/{version}/{path.name}'
        # Upload outside the web root and use an exclusive hard link for publication.
        remote = f'/var/www/.amanu-{version}-{run_id}-{digest}.tmp'
        run('scp', str(path), 'reina:' + remote)
        run('ssh', 'reina', f'set -e; echo "{digest}  {remote}" | sha256sum -c -; '
            f'install -d -m 755 {directory}; chmod 644 {remote}; '
            f'ln {remote} {directory}/{path.name} || cmp {remote} {directory}/{path.name}; unlink {remote}')
        public = Path(tmp) / 'public.exe'
        run('curl', '-fsS', '--max-time', '300', '-o', str(public), url)
        if sha256(public) != digest:
            raise ValueError('Public installer digest mismatch')
        print(url, digest, info['head_sha'], sep='\n')


if __name__ == '__main__':
    stage(*sys.argv[1:])
