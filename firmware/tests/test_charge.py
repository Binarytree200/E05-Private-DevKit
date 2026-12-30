"""Synthetic .text tests. No device image or external SDK needed."""
import struct
import unittest

from verify_charge import verify_charge


class ChargeTests(unittest.TestCase):
    def setUp(self):
        base = self.base = 0x0c000100
        self.code = bytearray(128)
        self.code[:20] = bytes.fromhex('01010814 0a001a00 01030000 64003200 dc000000')
        struct.pack_into('<I', self.code, 20, base + 36)
        struct.pack_into('<III', self.code, 24, 255, 0x100006, base + 40)
        self.symbols = {
            'charge_data': (base, 20),
            'platform_initcall_begin': (base + 20, 0),
            '__initcall_board_charge_init': (base + 20, 4),
            'platform_initcall_end': (base + 24, 0),
            'app_msg_handler_begin': (base + 24, 0),
            'bat_charge_msg_entry': (base + 24, 12),
            'app_msg_handler_end': (base + 36, 0),
        }
        for i, name in enumerate(('board_charge_init', 'app_charge_event_handler',
                                  'ldo5v_detect', 'charge_cc_check', 'charge_full_detect',
                                  'vbat_check', 'charge_start', 'charge_close',
                                  'charge_event_to_user')):
            self.symbols[name] = (base + 36 + 4*i, 4)

    def check(self):
        return verify_charge(self.code, self.base, self.symbols)

    def test_profile(self):
        result = self.check()
        self.assertEqual(result['configured_limit_mv'], 4200)
        self.assertFalse(result['hardware_tested'])

    def test_corrupt_fields_or_registration(self):
        for i in range(36):
            with self.subTest(offset=i):
                self.code[i] ^= 1
                with self.assertRaises(ValueError):
                    self.check()
                self.code[i] ^= 1

    def test_missing_code(self):
        for name in list(self.symbols):
            with self.subTest(symbol=name):
                saved = self.symbols.pop(name)
                with self.assertRaises(ValueError):
                    self.check()
                self.symbols[name] = saved

    def test_outside_text_or_table(self):
        for name, address, size in [('charge_data', self.base - 1, 20),
                                    ('charge_data', self.base, 19),
                                    ('vbat_check', self.base + len(self.code), 4),
                                    ('app_msg_handler_begin', self.base + 23, 0),
                                    ('platform_initcall_end', self.base + 23, 0)]:
            with self.subTest(symbol=name, size=size):
                saved = self.symbols[name]
                self.symbols[name] = (address, size)
                with self.assertRaises(ValueError):
                    self.check()
                self.symbols[name] = saved
