/* Replacement application protocol; no hardware operations. */
#ifndef E05_PROTOCOL_H
#define E05_PROTOCOL_H
#include <stdint.h>
#include <stddef.h>
#define E05_RX_MAX 4096
#define E05_TEXT_MAX 1800
struct e05_state {
    uint8_t authenticated, bound, ai_state, model, recording;
    uint16_t year;
    uint8_t time_received;
    uint8_t month, day, hour, minute, second;
    uint32_t revision, rejected, accepted;
    uint32_t uptime_ms, button_presses, echo_count;
    uint8_t button_raw, button_down, display_pattern;
    char transcript[1201], reply[E05_TEXT_MAX+1];
};
typedef int (*e05_tx_fn)(void *, const uint8_t *, size_t);
struct e05_protocol {
    struct e05_state state;
    uint8_t rx[E05_RX_MAX+6];
    size_t used;
    uint8_t serial;
    e05_tx_fn tx;
    void *context;
};
void e05_protocol_init(struct e05_protocol *, e05_tx_fn, void *);
void e05_protocol_auth(struct e05_protocol *, int);
void e05_protocol_feed(struct e05_protocol *, const uint8_t *, size_t);
#endif
