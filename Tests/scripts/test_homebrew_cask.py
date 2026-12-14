import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / 'scripts/update-homebrew-cask.py'
SPEC = importlib.util.spec_from_file_location('update_homebrew_cask', SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(MODULE)

SAMPLE_CASK = '''\
cask "amanu" do
  version "0.4.25"
  sha256 "232d93fc74ac577eaaa50c168cbcd3429317cbe61d401b8100b34de55d2c2dd7"

  url "https://github.com/gsamat/amanu/releases/download/v#{version}/amanu-v#{version}-macos-universal.dmg"
  name "Amanu"
  desc "Local-first automatic meeting recorder and transcriber"
  homepage "https://amanu.me/"
end
'''

NEW_SHA = 'cc0dfb24c932c47ac843898d3fd6d16a7dda50586ba23792f80a05260fd6395e'


class HomebrewCaskUpdaterTests(unittest.TestCase):
    def test_updates_version_and_sha256_preserving_rest_of_cask(self):
        updated = MODULE.updated_cask(SAMPLE_CASK, '0.6.7', NEW_SHA.upper())

        self.assertIn('  version "0.6.7"\n', updated)
        self.assertIn(f'  sha256 "{NEW_SHA}"\n', updated)
        self.assertIn('homepage "https://amanu.me/"', updated)

    def test_rejects_invalid_version_or_sha256(self):
        with self.assertRaises(ValueError):
            MODULE.updated_cask(SAMPLE_CASK, 'v0.6.7', NEW_SHA)
        with self.assertRaises(ValueError):
            MODULE.updated_cask(SAMPLE_CASK, '0.6.7', 'not-a-sha')

    def test_rejects_cask_missing_version_or_sha256(self):
        with self.assertRaises(ValueError):
            MODULE.updated_cask('cask "amanu" do\nend\n', '0.6.7', NEW_SHA)

    def test_cli_check_and_write_on_local_file(self):
        with tempfile.TemporaryDirectory() as temporary:
            cask = Path(temporary) / 'amanu.rb'
            cask.write_text(SAMPLE_CASK, encoding='utf-8')

            stale = subprocess.run(
                [sys.executable, str(SCRIPT), '--cask-file', str(cask),
                 '--version', '0.6.7', '--sha256', NEW_SHA, '--check'],
                capture_output=True, text=True, check=False,
            )
            self.assertNotEqual(stale.returncode, 0)

            write = subprocess.run(
                [sys.executable, str(SCRIPT), '--cask-file', str(cask),
                 '--version', '0.6.7', '--sha256', NEW_SHA, '--write'],
                capture_output=True, text=True, check=True,
            )
            self.assertIn('0.6.7', write.stdout)

            check = subprocess.run(
                [sys.executable, str(SCRIPT), '--cask-file', str(cask),
                 '--version', '0.6.7', '--sha256', NEW_SHA, '--check'],
                capture_output=True, text=True, check=True,
            )
            self.assertIn('matches 0.6.7', check.stdout)


if __name__ == '__main__':
    unittest.main()
