#ifndef E05_RUNTIME_H
#define E05_RUNTIME_H
#include "e05_protocol.h"
/* Remain zero until board/pipeline evidence and live validation exist. */
#define E05_AUDIO_VALIDATED 0
#define E05_TOUCH_VALIDATED 0
void e05_connected(uint16_t);
void e05_disconnected(uint16_t);
int e05_is_ccc(uint16_t);
int e05_att_write(void *,uint16_t,uint16_t,uint16_t,uint16_t,uint8_t *,uint16_t);
uint16_t e05_att_read(uint16_t,uint16_t,uint16_t,uint8_t *,uint16_t);
struct e05_face_state {
    uint32_t seconds;
    uint8_t synced;
    uint8_t diagnostics;
};
void e05_face_snapshot(struct e05_face_state *);
void e05_snapshot(struct e05_state *);
int e05_request_record(int);
#endif
