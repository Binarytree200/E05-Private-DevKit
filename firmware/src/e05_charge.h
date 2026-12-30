#ifndef E05_CHARGE_H
#define E05_CHARGE_H

/* Written by the app_core battery handler. A START event confirms that
 * the driver enabled charging, not that current reached the cell. */
enum {
    E05_POWER_BATTERY, E05_POWER_INPUT, E05_POWER_STARTED,
    E05_POWER_FULL, E05_POWER_WEAK
};
extern volatile unsigned e05_charge_status;

#endif
