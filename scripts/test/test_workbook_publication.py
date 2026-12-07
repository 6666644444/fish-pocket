import errno
import hashlib
import importlib.util
import os
from pathlib import Path
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from threading import Barrier

SCRIPT = Path(__file__).resolve().parents[2] / 'engine/plugins/ios-documents/publish_workbook.py'
SPEC = importlib.util.spec_from_file_location('publish_workbook', SCRIPT)
PUBLISH = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PUBLISH)


@unittest.skipUnless(os.name == 'posix', 'descriptor-relative publication requires POSIX')
class WorkbookPublication(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve() / 'workspace'
        self.root.mkdir()
        self.child = self.root / 'parent'
        self.child.mkdir()
        self.outside = self.root.parent / 'outside'
        self.outside.mkdir()
        info = self.root.stat()
        self.identity = [str(info.st_dev), str(info.st_ino)]

    def publish(self, payload=b'book', **kwargs):
        return PUBLISH.create_copy(str(self.root), 'parent/copy.xlsx', payload,
                                   hashlib.sha256(payload).hexdigest(), self.identity, **kwargs)

    def test_race_only_one_complete_copy_can_publish(self):
        barrier = Barrier(2)
        def create(payload):
            try:
                self.publish(payload, before_link=lambda: barrier.wait(4))
                return payload
            except FileExistsError as error:
                self.assertEqual(error.errno, errno.EEXIST)
                return None
        with ThreadPoolExecutor(2) as workers:
            results = list(workers.map(create, [b'one', b'two']))
        self.assertEqual(results.count(None), 1)
        self.assertIn((self.child / 'copy.xlsx').read_bytes(), results)
        self.assertEqual([f.name for f in self.child.iterdir()], ['copy.xlsx'])

    def test_symlink_replacement_during_publish_leaves_no_output(self):
        moved = self.root / 'moved'
        def replace():
            self.child.rename(moved)
            self.child.symlink_to(self.outside, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, 'destination directory changed'):
            self.publish(before_link=replace)
        self.assertEqual(list(moved.iterdir()), [])
        self.assertEqual(list(self.outside.iterdir()), [])
        with self.assertRaises(OSError):
            self.publish()

    def test_stale_root_and_occupied_symlink_are_refused(self):
        self.root.rename(self.root.parent / 'original')
        self.root.mkdir()
        self.child.mkdir()
        with self.assertRaisesRegex(ValueError, 'workspace changed'):
            self.publish()
        info = self.root.stat()
        self.identity = [str(info.st_dev), str(info.st_ino)]
        target = self.child / 'copy.xlsx'
        target.symlink_to(self.outside / 'target.xlsx')
        with self.assertRaises(FileExistsError):
            self.publish()
        self.assertTrue(target.is_symlink())
        self.assertEqual(list(self.outside.iterdir()), [])
