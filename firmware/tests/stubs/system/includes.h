#ifndef TEST_STUB_SYSTEM_H
#define TEST_STUB_SYSTEM_H
#include <stdint.h>
#include <string.h>
#include <stddef.h>
#include <assert.h>
typedef uint8_t u8;typedef uint16_t u16;typedef int OS_MUTEX;
static uint32_t fake_ms;static uint8_t authenticated,ccc,blocked;
static uint8_t sent[1024];static unsigned sent_n;
static int os_mutex_create(OS_MUTEX *m){*m=0;return 0;}
static int os_mutex_pend(OS_MUTEX *m,int ms){assert(!*m);*m=1;return 0;}
static int os_mutex_post(OS_MUTEX *m){assert(*m);*m=0;return 0;}
static int sys_timer_add(void *p,void(*fn)(void*),int ms){return 1;}
static uint32_t sys_timer_get_ms(void){return fake_ms;}
static uint16_t multi_att_get_ccc_config(uint16_t c,uint16_t a){return ccc;}
static void multi_att_set_ccc_config(uint16_t c,uint16_t a,uint16_t v){ccc=v;}
#define late_initcall(fn)
#define ATT_OP_NOTIFY 1
static int app_ble_att_send_data(void *h,uint16_t a,uint8_t *b,uint16_t n,int type){if(blocked)return -1;assert(n<=20 && sent_n+n<=sizeof(sent));memcpy(sent+sent_n,b,n);sent_n+=n;return 0;}
static int JL_rcsp_get_auth_flag_with_bthdl(uint16_t conn,uint8_t *addr){return authenticated;}
#endif
