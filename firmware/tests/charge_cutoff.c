/* Run the SDK's real full detector against synthetic ADC and PMU inputs.
 * The event callback never dispatches to app_core, modelling a stalled UI. */
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
typedef uint8_t u8;
typedef uint16_t u16;
typedef uint32_t u32;
#define BIT(n) (1u << (n))
#include "profile.h"
#include "br35_charge.h"
#define log_info(...)
#define log_debug(...)
#define __this (&state)
static struct charge_platform_data platform = {
    .charge_full_mA = TCFG_CHARGE_FULL_MA, .charge_mA = TCFG_CHARGE_MA
};
static struct {
    struct charge_platform_data *data;
    unsigned init_ok, full_voltage, charge_timer;
} state = { &platform, 1, 4200, 1 };
static unsigned voltage = 4192, progi = 114, online = 1;
static unsigned enabled = 1, go = 1, loop1 = 1, loop2 = 1, nvdc = 1, events;
#define LVCMP_DET_GET() online
#define CHARGE_EN(x) (enabled = (x))
#define CHGGO_EN(x) (go = (x))
#define CHG_VILOOP_EN(x) (loop1 = (x))
#define CHG_VILOOP2_EN(x) (loop2 = (x))
#define PMU_NVDC_EN(x) (nvdc = (x))
enum { AD_CH_PMU_VBAT, AD_CH_PMU_PROGI, AD_CH_PMU_VBAT_DIV = 4 };
static u16 adc_get_voltage(int channel)
{
    return channel == AD_CH_PMU_VBAT ? voltage / AD_CH_PMU_VBAT_DIV : progi;
}
static void charge_event_to_user(u8 event)
{
    assert(event == CHARGE_EVENT_CHARGE_FULL);
    assert(!enabled && !go && !loop1 && !loop2 && nvdc);
    events++;
}
static void sys_timer_del(unsigned id) { assert(id == 1); }
#include "cutoff.inc"

int main(void)
{
    /* The SDK requires more than eight consecutive 1 s samples below 20 mA. */
    for (int i = 0; i < 8; i++) charge_full_detect(NULL);
    assert(enabled && !events);
    online = 0;
    charge_full_detect(NULL);
    online = 1;
    assert(charge_full_cnt == 0);
    voltage = 4000;
    for (int i = 0; i < 12; i++) charge_full_detect(NULL);
    assert(enabled && !events);
    voltage = 4192;
    progi = 120; /* exactly the 20 mA threshold with SDK fallback calibration */
    for (int i = 0; i < 12; i++) charge_full_detect(NULL);
    assert(enabled && !events);
    progi = 114; /* 19 mA */
    for (int i = 0; i < 8; i++) charge_full_detect(NULL);
    assert(enabled && !events);
    charge_full_detect(NULL);
    assert(events == 1 && !enabled && !go && !state.charge_timer);
    puts("PASS: BR35 termination filter, voltage/current boundaries, cutoff before event delivery");
}
