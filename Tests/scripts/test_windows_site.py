import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from scripts import windows_site as site


class SiteTests(unittest.TestCase):
    def manifest(self, value):
        url = f'https://amanu.me/downloads/windows-store/{value}/Amanu-{value}-Setup.exe'
        return {'PackageIdentifier': site.STORE_ID,
                'Versions': [{'PackageVersion': value, 'Installers': [{'InstallerUrl': url}]}]}

    def test_windows_only_release_selection(self):
        def release(v, preview=False):
            name = f'Amanu-{v}-Setup.exe'
            return dict(tag_name='windows-v' + v, draft=False, prerelease=preview,
                        assets=[dict(name=name, state='uploaded', size=5,
                                     browser_download_url=f'https://github.com/gsamat/amanu/releases/download/windows-v{v}/{name}')])
        rows = [release('0.6.10'), release('0.6.9'), release('0.6.11', True)]
        self.assertEqual(site.public_downloads(rows, windows_only=True)['Windows'][0], '0.6.10')
        rows[0]['assets'][0]['browser_download_url'] = 'https://example.com/'
        with self.assertRaises(ValueError):
            site.public_downloads(rows, windows_only=True)

    def test_only_current_public_package(self):
        for value in ('0.6.3', '0.6.8'):
            self.assertFalse(site.store_ready(self.manifest(value), '0.6.8'))
        self.assertTrue(site.store_ready(self.manifest('0.6.9'), '0.6.8'))
        self.assertFalse(site.store_ready(self.manifest('0.6.9'), '0.6.10'))
        bad = self.manifest('0.6.10')
        bad['Versions'][0]['Installers'][0]['InstallerUrl'] = 'https://example.com/'
        self.assertFalse(site.store_ready(bad, '0.6.10'))

    def test_both_languages_reversible(self):
        for name in ('index.html', 'ru/index.html'):
            original = (Path(__file__).resolve().parents[2] / 'landing' / name).read_text()
            ru = name.startswith('ru/')
            active = site.render(original, True, ru)
            self.assertEqual(active.count(site.STORE_URL), 2)
            self.assertEqual(active.count('href="/win.exe"'), 2)
            self.assertEqual(active, site.render(active, True, ru))
            self.assertEqual(original, site.render(active, False, ru))

    def test_no_downgrade_and_restore_on_invalid_config(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(site, 'REDIRECT', Path(tmp) / 'redirect'):
            old = 'return 302 https://github.com/gsamat/amanu/releases/download/windows-v0.6.8/Amanu-0.6.8-Setup.exe;\n'
            site.REDIRECT.write_text(old)
            with self.assertRaises(ValueError):
                site.redirect(old.split()[2][:-1].replace('0.6.8', '0.6.7'))
            with patch.object(site, 'urlopen') as request, patch.object(site.subprocess, 'run', side_effect=OSError):
                response = request.return_value.__enter__.return_value
                response.status = 200
                response.headers = {'Content-Length': '123'}
                with self.assertRaises(OSError):
                    site.redirect(old.split()[2][:-1].replace('0.6.8', '0.6.9'))
            self.assertEqual(site.REDIRECT.read_text(), old)


if __name__ == '__main__':
    unittest.main()
