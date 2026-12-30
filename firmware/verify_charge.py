"""Check real BR35 charging objects and registrations in the linked .text."""
import struct

# BR35 charge_platform_data. Values are register selectors, not measurements.
# Last four fields are off/on/keep filter counts (2 ms units) and reserved.
PROFILE = struct.pack('<4B2H3Bx4H', 1, 1, 8, 20, 10, 26, 1, 3, 0, 100, 50, 220, 0)


def verify_charge(code, base, symbols):
    def obj(name, length=None, table=None):
        if name not in symbols:
            raise ValueError(f'missing BR35 charging symbol: {name}')
        address, size = symbols[name]
        offset = address - base
        if size <= 0 or offset < 0 or offset + size > len(code):
            raise ValueError(f'{name} outside loadable .text')
        if length is not None and size != length:
            raise ValueError(f'unexpected {name} size: {size}')
        if table:
            first = symbols.get(table + '_begin', (0,))[0]
            end = symbols.get(table + '_end', (0,))[0]
            if not (base <= first <= address < address + size <= end <= base + len(code)
                    and (address - first) % size == 0):
                raise ValueError(f'{name} outside {table} table or misaligned')
        return code[offset:offset + size]

    def pointer(name):
        obj(name)
        return symbols[name][0]

    if obj('charge_data', len(PROFILE)) != PROFILE:
        raise ValueError('unexpected E05 charge_data (profile, filters or cutoff changed)')
    init, = struct.unpack('<I', obj('__initcall_board_charge_init', 4, 'platform_initcall'))
    if init != pointer('board_charge_init'):
        raise ValueError('BR35 charging init not registered')
    owner, source, handler = struct.unpack('<III', obj('bat_charge_msg_entry', 12, 'app_msg_handler'))
    # Q_MSG + 6 = MSG_FROM_BATTERY in the pinned SDK.
    if (owner, source, handler) != (0xff, 0x100006, pointer('app_charge_event_handler')):
        raise ValueError('invalid E05 battery event registration')
    for function in ('ldo5v_detect', 'charge_cc_check', 'charge_full_detect', 'vbat_check',
                     'charge_start', 'charge_close', 'charge_event_to_user'):
        obj(function)
    return {
        'board_init_registered': True,
        'battery_handler_registered': True,
        'configured_limit_mv': 4200,
        'trickle_ma': 20,
        'constant_current_ma': 200,
        'termination_ma': 20,
        'hardware_tested': False,
    }
