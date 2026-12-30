#include "system/includes.h"
#include "app_config.h"
#include "btstack/bluetooth.h"
#include "app_ble_spp_api.h"
#include "JL_rcsp_api.h"
#include "JL_rcsp_protocol.h"
#include "e05_runtime.h"
#include "gpio.h"
#include "e05_diag.h"

static struct e05_protocol protocol;
static OS_MUTEX lock;
static uint16_t connection;
static uint8_t linked;
static uint32_t last_rx;
static void *ble_handle;
static uint8_t queue[512];
static unsigned read_pos,write_pos;
static int ready;
static uint8_t key_candidate, key_stable;
static uint32_t key_since, press_started, clock_tick;
static int press_armed;
static struct e05_face_state face;

/* Called under the protocol lock. Unsigned deltas also handle timer wrap. */
static void advance_clock(uint32_t now)
{
    uint32_t elapsed = (now - clock_tick) / 1000;
    clock_tick += elapsed * 1000;
    face.seconds = (face.seconds + elapsed) % 86400;
}

static int enqueue(void *unused,const uint8_t *b,size_t n)
{
    size_t i;
    if(n>sizeof(queue)-(write_pos-read_pos))return -1;
    for(i=0;i<n;i++)queue[(write_pos++)%sizeof(queue)]=b[i];
    return 0;
}
static void pump(void *unused)
{
    uint8_t buf[20];unsigned i,n;
    if(!ready)return;
    e05_diag_pump_count++;
    os_mutex_pend(&lock,0);
    protocol.state.uptime_ms=sys_timer_get_ms();
    advance_clock(protocol.state.uptime_ms);
    protocol.state.button_raw=(gpio_read(IO_PORTC_10)?1:0)|(gpio_read(IO_PORTC_11)?2:0);
    {
        uint8_t down = protocol.state.button_raw == 0;
        if(down!=key_candidate){key_candidate=down;key_since=protocol.state.uptime_ms;}
        if(down!=key_stable && (uint32_t)(protocol.state.uptime_ms-key_since)>=60){
            key_stable=down;
            if (down) {
                protocol.state.button_presses++;
                press_started = key_since;
            } else {
                if (press_armed && key_since - press_started < 1500)
                    face.diagnostics ^= 1;
                press_armed = 1;
            }
        }
        if (!down && !key_stable) press_armed = 1;
        protocol.state.button_down=key_stable;
    }
    if(protocol.used && (uint32_t)(sys_timer_get_ms()-last_rx)>2000){protocol.used=0;protocol.state.rejected++;}
    if(!linked||!ble_handle||!multi_att_get_ccc_config(connection,0x19))goto done;
    n=write_pos-read_pos;if(n>sizeof(buf))n=sizeof(buf);
    for(i=0;i<n;i++)buf[i]=queue[(read_pos+i)%sizeof(queue)];
    if(n && app_ble_att_send_data(ble_handle,0x18,buf,n,ATT_OP_NOTIFY)==0)read_pos+=n;
 done:os_mutex_post(&lock);
}
static int e05_init(void)
{
    os_mutex_create(&lock);e05_protocol_init(&protocol,enqueue,NULL);ready=1;
    sys_timer_add(NULL,pump,20);return 0;
}
late_initcall(e05_init);

void e05_connected(uint16_t h)
{
    if(!ready)return;
    os_mutex_pend(&lock,0);
    if(!linked){linked=1;connection=h;e05_protocol_init(&protocol,enqueue,NULL);read_pos=write_pos=0;}
    os_mutex_post(&lock);
}
void e05_disconnected(uint16_t h)
{
    if(!ready)return;
    os_mutex_pend(&lock,0);
    if(linked && connection==h){linked=0;connection=0;ble_handle=NULL;read_pos=write_pos=0;e05_protocol_init(&protocol,enqueue,NULL);}
    os_mutex_post(&lock);
}
int e05_is_ccc(uint16_t h){return h==0x19||h==0x1e||h==0x21;}
int e05_att_write(void *hdl,uint16_t conn,uint16_t attr,uint16_t mode,uint16_t off,uint8_t *b,uint16_t n)
{
    int ours=e05_is_ccc(attr)||attr==0x1b;
    if(!ours)return 0;
    if(!ready||mode||off)return 1;
    os_mutex_pend(&lock,0);
    if(!linked||conn!=connection)goto done;
    ble_handle=hdl;
    if(e05_is_ccc(attr)){
        if(n==2 && b[1]==0 && b[0]<=1)multi_att_set_ccc_config(conn,attr,b[0]);
    }else{
        e05_protocol_auth(&protocol,JL_rcsp_get_auth_flag_with_bthdl(conn,NULL));
        last_rx=sys_timer_get_ms();
        e05_protocol_feed(&protocol,b,n);
        if (protocol.state.time_received) {
            face.seconds = protocol.state.hour * 3600u + protocol.state.minute * 60u + protocol.state.second;
            face.synced = 1;
            clock_tick = last_rx;
            protocol.state.time_received = 0;
        }
    }
 done:os_mutex_post(&lock);return 1;
}
uint16_t e05_att_read(uint16_t conn,uint16_t attr,uint16_t off,uint8_t *b,uint16_t n)
{
    uint8_t val[2];unsigned len;
    val[0]=multi_att_get_ccc_config(conn,attr);val[1]=0;
    if(!b)return 2;if(off>=2)return 0;
    len=2-off;if(len>n)len=n;memcpy(b,val+off,len);return len;
}
void e05_face_snapshot(struct e05_face_state *out)
{
    if (!ready) { memset(out, 0, sizeof(*out)); return; }
    os_mutex_pend(&lock, 0);
    *out = face;
    os_mutex_post(&lock);
}
void e05_snapshot(struct e05_state *out)
{
    if(!ready){memset(out,0,sizeof(*out));return;}
    os_mutex_pend(&lock,0);memcpy(out,&protocol.state,sizeof(*out));os_mutex_post(&lock);
}
int e05_request_record(int on)
{
    /* Audio code links for inspection, but do not claim recording without a
     * verified ADC pin, audio pipeline config and failure propagation. */
    return -1;
}

/* V0.1 has no external JieLi image resource package. Reject resource opens;
 * the replacement UI uses C objects and built-in fonts only. */
void *lv_res_fopen(const char *name, const char *mode) { return NULL; }
int lv_res_fget_attrs(void *file, void *attrs) { return -1; }
int lv_res_fclose(void *file) { return -1; }
/* Deliberately disconnected input backend while the controller is unidentified. */
void get_touch_x_y_status(int32_t *x, int32_t *y, uint8_t *pressed)
{
    *x=0; *y=0; *pressed=0;
}
