import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile

from dist.build import build, release_name


class DistributionTests(unittest.TestCase):
    def test_rebuild_only_packages_runtime_files(self) -> None:
        with TemporaryDirectory() as temporary:
            root = Path(temporary)
            dist = root / "dist"
            dist.mkdir()
            files = {
                "info.json": b'{"name":"example-mod","version":"1.2.3"}',
                "control.lua": b"-- test mod",
                "thumbnail.png": b"image",
            }
            for name, content in files.items():
                _ = (root / name).write_bytes(content)
            for path in (
                "tests/spec.lua",
                ".git/config",
                "dist/old.zip",
                "dist/build.py",
            ):
                extra = root / path
                extra.parent.mkdir(exist_ok=True)
                extra.touch()

            archive = build(dist)
            self.assertEqual(archive, dist / "example-mod_1.2.3.zip")
            with ZipFile(archive) as package:
                self.assertCountEqual(
                    package.namelist(), [f"{archive.stem}/{name}" for name in files]
                )
                for name, content in files.items():
                    self.assertEqual(package.read(f"{archive.stem}/{name}"), content)

            original = archive.read_bytes()
            self.assertEqual(build(dist).read_bytes(), original)
            (root / "control.lua").unlink()
            with self.assertRaises(FileNotFoundError):
                _ = build(dist)
            self.assertEqual(archive.read_bytes(), original)

    def test_rejects_unsafe_names_and_invalid_versions(self) -> None:
        for info in (
            b"{}",
            b'{"name":"../other","version":"1.0.0"}',
            b'{"name":"mod","version":"1.0"}',
            b'{"name":"mod","version":"1.0.65536"}',
        ):
            with self.subTest(info=info), self.assertRaises(ValueError):
                _ = release_name(info)
