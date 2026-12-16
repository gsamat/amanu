"""Refresh the Windows redirect and gate Store buttons on public catalog data."""
import json
import os
import re
import runpy
import subprocess
import tempfile
from pathlib import Path
from urllib.request import Request, urlopen

SITE = Path('/var/www/amanu')
REDIRECT = Path('/etc/nginx/amanu-windows.inc')
STORE_ID = 'XP9C837MVW02QB'
STORE_URL = 'https://apps.microsoft.com/detail/' + STORE_ID
MARKER = '<!-- windows-store -->'
public_downloads = runpy.run_path(str(Path(__file__).with_name('update-readme-downloads.py')))['public_downloads']


def get(url):
    with urlopen(Request(url, headers={'User-Agent': 'Amanu-release-check'}), timeout=30) as response:
        return json.load(response)


def version(value):
    if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', value):
        raise ValueError(value)
    return tuple(map(int, value.split('.')))


def store_ready(data, stable):
    if data['PackageIdentifier'] != STORE_ID:
        raise ValueError('Unexpected Store product')
    current = data['Versions'][0]
    number = current['PackageVersion']
    expected = f'https://amanu.me/downloads/windows-store/{number}/Amanu-{number}-Setup.exe'
    return (version(number) >= max(version(stable), (0, 6, 9))
            and bool(current['Installers'])
            and all(i['InstallerUrl'] == expected for i in current['Installers']))


def render(html, enabled, russian):
    if html.count(MARKER) != 2 or html.count('href="/win.exe"') != 2:
        raise ValueError('Unexpected download markup')
    label = 'Установить из Microsoft Store' if russian else 'Install from Microsoft Store'
    button = f'<a class="btn btn-ghost" data-store href="{STORE_URL}">{label}</a>'
    return html.replace(MARKER + button, MARKER).replace(MARKER, MARKER + (button if enabled else ''))


def replace(path, text):
    with tempfile.NamedTemporaryFile(dir=path.parent, mode='w', delete=False) as tmp:
        tmp.write(text)
        os.fchmod(tmp.fileno(), 0o644)
    os.replace(tmp.name, path)


def redirect(url):
    previous = REDIRECT.read_text()
    target = f'return 302 {url};\n'
    if previous != target:
        old = re.search(r'/windows-v([0-9.]+)/', previous)
        if not old or version(old[1]) > version(url.split('/windows-v')[1].split('/')[0]):
            raise ValueError('Refusing to downgrade the Windows redirect')
        with urlopen(Request(url, method='HEAD'), timeout=45) as response:
            if response.status != 200 or int(response.headers['Content-Length']) <= 0:
                raise ValueError('Missing installer')
        replace(REDIRECT, target)
        try:
            subprocess.run(['nginx', '-t'], check=True)
            subprocess.run(['systemctl', 'reload', 'nginx'], check=True)
        except Exception:
            replace(REDIRECT, previous)
            raise


def main():
    releases = get('https://api.github.com/repos/gsamat/amanu/releases?per_page=100')
    stable, url = public_downloads(releases, windows_only=True)['Windows']
    version(stable)
    redirect(url)
    print('Windows', stable, flush=True)
    ready = True
    for market in ('US', 'LV'):
        data = get(f'https://storeedgefd.dsx.mp.microsoft.com/v9.0/packageManifests/{STORE_ID}?Market={market}')['Data']
        print('Store', market, data['Versions'][0]['PackageVersion'], flush=True)
        ready &= store_ready(data, stable)
    for name in ('index.html', 'ru/index.html'):
        path = SITE / name
        original = path.read_text()
        updated = render(original, ready, name.startswith('ru/'))
        if original != updated:
            if path.read_text() != original:
                raise RuntimeError('Concurrent website deployment')
            replace(path, updated)


if __name__ == '__main__':
    main()
