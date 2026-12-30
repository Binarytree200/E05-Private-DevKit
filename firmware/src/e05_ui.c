#include "system/includes.h"
#include "lvgl.h"
#include "e05_runtime.h"
#include "e05_diag.h"
#include "power/power_reset.h"

extern const lv_font_t e05_font_18;
static lv_obj_t *heading, *value, *caption, *details, *hint, *bars[6];
static struct e05_state device;
static unsigned reset_mask;
static const char *reset_name;

static lv_obj_t *label(lv_obj_t *screen, int y)
{
    lv_obj_t *item = lv_label_create(screen);
    lv_obj_set_style_text_align(item, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_align(item, LV_ALIGN_TOP_MID, 0, y);
    return item;
}

static void refresh(lv_timer_t *timer)
{
    static const unsigned colors[] = {0xec5959,0x55d992,0x619eed,0xffffff,0,0x808080};
    static char clock_text[24], status_text[96], reset_text[64];
    static int last_page = -1, last_pattern = -1, last_sync = -1, last_link = -1;
    static unsigned long last_second;
    struct e05_face_state face;
    e05_face_snapshot(&face);
    e05_snapshot(&device);
    unsigned long uptime = sys_timer_get_ms() / 1000u;
    unsigned long seconds = face.synced && !face.diagnostics ? face.seconds : uptime;
    int link = device.bound ? 2 : device.authenticated ? 1 : 0;
    const char *link_labels[] = {"未连接", "已认证", "已绑定"};
    int page_changed = last_page != face.diagnostics;

    if (page_changed) {
        lv_label_set_text_static(heading, face.diagnostics ? "硬件诊断" : "E05  开发徽章");
        lv_label_set_text_static(hint, face.diagnostics ? "短按按键返回表盘" : "短按按键查看诊断");
    }
    if (page_changed || last_sync != face.synced) {
        if (face.diagnostics) {
            lv_snprintf(reset_text, sizeof(reset_text), "复位 %s   %08x", reset_name, reset_mask);
            lv_label_set_text_static(caption, reset_text);
        } else {
            lv_label_set_text_static(caption, face.synced ? "本地时间" : "本次运行时长");
        }
    }
    if (page_changed || last_second != seconds) {
        if (face.diagnostics)
            lv_snprintf(clock_text, sizeof(clock_text), "%lus", seconds);
        else
            lv_snprintf(clock_text, sizeof(clock_text), "%02lu:%02lu:%02lu", seconds/3600, seconds/60%60, seconds%60);
        lv_label_set_text_static(value, clock_text);
    }
    if (page_changed || last_link != link || face.diagnostics) {
        if (face.diagnostics)
            lv_snprintf(status_text, sizeof(status_text), "按键 %u   定时 %u\n蓝牙 %s   阶段 %u",
                        device.button_raw, e05_diag_pump_count, link_labels[link], e05_diag_stage);
        else
            lv_snprintf(status_text, sizeof(status_text), "蓝牙  %s", link_labels[link]);
        lv_label_set_text_static(details, status_text);
    }
    if (page_changed || last_pattern != device.display_pattern) {
        for (unsigned i = 0; i < 6; i++) {
            if (face.diagnostics) {
                unsigned index = device.display_pattern ? device.display_pattern - 1 : i;
                lv_obj_clear_flag(bars[i], LV_OBJ_FLAG_HIDDEN);
                lv_obj_set_style_bg_color(bars[i], lv_color_hex(colors[index]), 0);
            } else {
                lv_obj_add_flag(bars[i], LV_OBJ_FLAG_HIDDEN);
            }
        }
    }
    last_page = face.diagnostics;
    last_pattern = device.display_pattern;
    last_link = link;
    last_sync = face.synced;
    last_second = seconds;
}

void jl_gui_init(void)
{
    lv_obj_t *screen = lv_scr_act();
    for (unsigned i = 0; i < 30; i++)
        if (is_reset_source((enum RST_REASON)i)) reset_mask |= 1u << i;
    if (is_system_reset(EXCEPTION_FLAG)) reset_name = "异常";
    else if (is_system_reset(ASSERT_FLAG)) reset_name = "断言";
    else if (is_reset_source(P33_WDT_RST) || is_reset_source(P11_WDT_RST)) reset_name = "看门狗";
    else if (is_reset_source(P33_PPINR_RST)) reset_name = "长按键";
    else if (is_reset_source(P33_VDDIO_LVD_RST)) reset_name = "低电压";
    else if (is_reset_source(P33_SOFT_RST) || is_reset_source(MSYS_SOFT_RST)) reset_name = "软件";
    else reset_name = "其他";
    lv_obj_set_style_bg_color(screen, lv_color_hex(0x111d29), 0);
    lv_obj_set_style_text_color(screen, lv_color_hex(0xeef3f7), 0);
    lv_obj_set_style_text_font(screen, &e05_font_18, 0);
    heading = label(screen, 45);
    value = label(screen, 91);
    lv_obj_set_style_text_font(value, &lv_font_montserrat_36, 0);
    caption = label(screen, 145);
    lv_obj_set_style_text_color(caption, lv_color_hex(0x85d9bd), 0);
    details = label(screen, 201);
    hint = label(screen, 284);
    for (unsigned i = 0; i < 6; i++) {
        bars[i] = lv_obj_create(screen);
        lv_obj_remove_style_all(bars[i]);
        lv_obj_set_size(bars[i], 32, 8);
        lv_obj_align(bars[i], LV_ALIGN_TOP_MID, ((int)i * 32) - 80, 180);
        lv_obj_set_style_bg_opa(bars[i], LV_OPA_COVER, 0);
    }
    refresh(NULL);
    lv_timer_create(refresh, 250, NULL);
}
