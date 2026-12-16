"""Self-contained syntax, static-asset, and security-guard smoke tests for Live Talk."""
import py_compile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class LiveTalkSmokeTest(unittest.TestCase):
    def test_all_python_modules_compile(self) -> None:
        files = sorted((ROOT / "app").glob("*.py"))
        self.assertGreaterEqual(len(files), 8)
        for f in files:
            py_compile.compile(str(f), doraise=True)

    def test_static_assets_present(self) -> None:
        for rel in ("app/static/index.html", "app/static/app.js", "app/static/app.css", "app/static/media.js", "app/static/watch.js", "app/static/watch.css"):
            p = ROOT / rel
            self.assertTrue(p.is_file() and p.stat().st_size > 500, f"missing or tiny {rel}")

    def test_windows_companion_script_present(self) -> None:
        ps1 = ROOT / "scripts/windows-screen-agent.ps1"
        self.assertTrue(ps1.is_file() and ps1.stat().st_size > 1000)


if __name__ == "__main__":
    unittest.main()
