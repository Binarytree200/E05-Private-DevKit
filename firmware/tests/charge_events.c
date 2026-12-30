/* Host integration test. The build supplies the actual patched SDK handler
 * and enum declarations, with their target-only includes removed. */
#include <assert.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdint.h>
#include "e05_charge.h"
typedef uint8_t u8;
typedef uint16_t u16;
typedef uint32_t u32;
#include "profile.h"
#include "br35_charge.h"
#include "battery_manager.h"
#include "app_charge.h"
#undef for_each_app_charge_handler
#define for_each_app_charge_handler(p) for ((p) = NULL; (p); ++(p))
#define APP_MSG_HANDLER(name) static const struct msg_entry name
#define log_info(...)
#define FALSE false
#define CONFIG_LVGL_UI_ENABLE 1
enum { MSG_FROM_BATTERY, APP_MODE_POWERON, APP_MODE_IDLE, APP_MODE_BT,
       APP_MSG_GOTO_MODE, PWR_LDO15, SLAVE_MODE, POWEROFF_POWER_KEEP,
       POWEROFF_RESET, POWEROFF_NORMAL, WDT_32S, WDT_4S };
struct msg_entry { int owner, from; int (*handler)(int *); };
static struct { int goto_poweroff_flag, play_poweron_tone; } app_var;
static int mode, starts, stops, shutdowns, boots;
static bool low;
u8 get_charge_poweron_en(void) { return TCFG_CHARGE_POWERON_ENABLE; }
u8 get_charge_online_flag(void) { return 1; }
u8 get_lvcmp_det(void) { return 1; }
u8 get_ldo5v_online_hw(void) { return 1; }
void charge_start(void) { starts++; }
void charge_close(void) { stops++; }
void charge_check_and_set_pinr(u8 value) { (void)value; }
void batmgr_send_msg(enum battery_msg event, int arg) { (void)event; (void)arg; }
static bool app_in_mode(int which) { return which == mode; }
static bool get_vbat_need_shutdown(void) { return low; }
static void power_set_soft_poweroff(void) { shutdowns++; }
static void power_set_mode(int which) { assert(which == PWR_LDO15); }
static void app_send_message(int msg, int which)
{
    assert(msg == APP_MSG_GOTO_MODE && which == APP_MODE_POWERON);
    boots++;
}
static void cpu_reset(void) { assert(0); }
static void vbat_timer_delete(void) { assert(0); }
static void wdt_init(int t) { (void)t; assert(0); }
static void sys_enter_soft_poweroff(int type) { (void)type; assert(0); }

#include "handler.inc"

static void send_event(int code, unsigned expected)
{
    int msg[2] = { code, 0 };
    assert(bat_charge_msg_entry.handler(msg) == 0);
    assert(e05_charge_status == expected);
}

int main(void)
{
    assert(TCFG_CHARGE_ENABLE && TCFG_SYS_LVD_EN && !TCFG_RECHARGE_ENABLE);
    assert(bat_charge_msg_entry.from == MSG_FROM_BATTERY && bat_charge_msg_entry.owner == 0xff);
    assert(e05_charge_status == E05_POWER_BATTERY);
    mode = APP_MODE_POWERON;
    send_event(CHARGE_EVENT_LDO5V_IN, E05_POWER_INPUT);
    assert(starts == 1 && stops == 0);
    send_event(CHARGE_EVENT_CHARGE_START, E05_POWER_STARTED);
    send_event(CHARGE_EVENT_CHARGE_FULL, E05_POWER_FULL);
    send_event(CHARGE_EVENT_CHARGE_CLOSE, E05_POWER_FULL);
    assert(stops == 1 && get_charge_full_flag());
    send_event(CHARGE_EVENT_LDO5V_OFF, E05_POWER_BATTERY);
    send_event(CHARGE_EVENT_CHARGE_CLOSE, E05_POWER_BATTERY);
    assert(!get_charge_full_flag() && stops == 2 && !boots && !shutdowns);

    mode = APP_MODE_BT;
    send_event(CHARGE_EVENT_LDO5V_IN, E05_POWER_INPUT);
    send_event(CHARGE_EVENT_LDO5V_KEEP, E05_POWER_WEAK);
    send_event(CHARGE_EVENT_CHARGE_START, E05_POWER_WEAK); /* stale */
    send_event(CHARGE_EVENT_CHARGE_CLOSE, E05_POWER_WEAK);
    assert(starts == 2 && stops == 3);
    send_event(CHARGE_EVENT_LDO5V_IN, E05_POWER_INPUT);
    send_event(CHARGE_EVENT_CHARGE_START, E05_POWER_STARTED);
    send_event(CHARGE_EVENT_LDO5V_OFF, E05_POWER_BATTERY);
    assert(starts == 3 && stops == 4 && !boots && !shutdowns);

    mode = APP_MODE_IDLE;
    low = true;
    send_event(CHARGE_EVENT_LDO5V_IN, E05_POWER_INPUT);
    send_event(CHARGE_EVENT_LDO5V_OFF, E05_POWER_BATTERY);
    assert(shutdowns == 1 && !boots);
    low = false;
    send_event(CHARGE_EVENT_LDO5V_IN, E05_POWER_INPUT);
    send_event(CHARGE_EVENT_LDO5V_OFF, E05_POWER_BATTERY);
    assert(shutdowns == 1 && boots == 1 && starts == 5 && stops == 6);
    puts("PASS: SDK handler / insert, full, weak input, removal, low-battery idle");
}
