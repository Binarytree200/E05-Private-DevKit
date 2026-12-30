"""Exercise app-only boundaries with synthetic buffers, no real boot or device data."""
import unittest
from unittest.mock import patch

import package_application as app


class LayoutTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.before = bytes(0x1000000)

    def test_exact_map(self):
        self.assertEqual((app.START, app.DATA, app.DATA + app.N, app.END),
                         (0x2000, 0x2100, 0x111f40, 0x112000))
        self.assertEqual(app.END - app.DATA - app.N, 192)
        self.assertEqual(app.BOOT_SHA,
                         '45d11c7a105e1e617e066b83326d7a6894d6f0ca9c8969864d429c1a850fb05a')

    def test_unrecognized_boot(self):
        with self.assertRaisesRegex(ValueError, 'unverified recovery'):
            app.plan(self.before, self.before)

    def test_sizes(self):
        with self.assertRaisesRegex(ValueError, '16 MiB'):
            app.plan(self.before, self.before[:-1])
        for data in (b'', bytes(app.N + 1)):
            with self.assertRaisesRegex(ValueError, 'app size'):
                app.build(self.before, data, 0)

    def test_protected_bytes(self):
        changed = bytearray(self.before)
        with patch.object(app, 'BOOT_SHA', app.sha(self.before[:0x2000])):
            for offset in (0, 4095, 4096, 8191, 0x111f40, 0x111fff, 0x112000, 0xffffff):
                with self.subTest(offset=hex(offset)):
                    changed[offset] = 1
                    with self.assertRaisesRegex(ValueError, 'protected region'):
                        app.plan(self.before, changed)
                    changed[offset] = 0

    def test_erase_units_and_order(self):
        with patch.object(app, 'BOOT_SHA', app.sha(self.before[:0x2000])):
            self.assertEqual(app.plan(self.before, self.before), [])
            changed = bytearray(self.before)
            changed[0x111f3f] = 1
            self.assertEqual(app.plan(self.before, changed), [0x111000])
            changed[0x2000:0x111f40] = b'\xff' * (0x111f40 - 0x2000)
            expected = list(range(0x3000, 0x112000, 4096)) + [0x2000]
            self.assertEqual(len(expected), 272)
            self.assertEqual(app.plan(self.before, changed), expected)
