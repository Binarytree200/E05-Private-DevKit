#include "e05_protocol.h"
#include <string.h>

static int send_frame(struct e05_protocol *p, uint8_t cmd, const uint8_t *data, size_t n)
{
    uint8_t packet[70], sum=0;
    size_t i;
    if (n>64 || !p->tx) return -1;
    packet[0]=0x9e; packet[2]=((p->serial++ & 15)<<3)|1|(n>14?4:0);
    packet[3]=cmd; packet[4]=(uint8_t)n; packet[5]=0;
    if(n) memcpy(packet+6,data,n);
    for(i=2;i<n+6;i++) sum+=packet[i];
    packet[1]=sum;
    return p->tx(p->context,packet,n+6);
}

/* Reject malformed UTF-8, embedded NUL and excessive lengths. */
static int text_copy(char *out, size_t capacity, const uint8_t *in, size_t n)
{
    size_t i=0,j; unsigned cp,k;
    if(n>=capacity) return -1;
    while(i<n) {
        uint8_t c=in[i++];
        if(!c) return -1;
        if(c<0x80) continue;
        if(c>=0xc2 && c<=0xdf){k=1;cp=c&31;}
        else if(c>=0xe0 && c<=0xef){k=2;cp=c&15;}
        else if(c>=0xf0 && c<=0xf4){k=3;cp=c&7;}
        else return -1;
        if(i+k>n)return -1;
        for(j=0;j<k;j++){c=in[i++];if((c&0xc0)!=0x80)return -1;cp=(cp<<6)|(c&63);}
        if((k==1 && cp<0x80)||(k==2 && cp<0x800)||(k==3 && cp<0x10000)||
           (cp>=0xd800 && cp<=0xdfff)||cp>0x10ffff)return -1;
    }
    memcpy(out,in,n);out[n]=0;return 0;
}

static int valid_date(const uint8_t *b)
{
    static const uint8_t days[]={31,28,31,30,31,30,31,31,30,31,30,31};
    unsigned y=b[0]|((unsigned)b[1]<<8), d;
    if(y<2020||y>2199||b[2]<1||b[2]>12||b[4]>23||b[5]>59||b[6]>59)return 0;
    d=days[b[2]-1]+(b[2]==2 && y%4==0 && (y%100!=0||y%400==0));
    return b[3]>=1 && b[3]<=d;
}

static void handle(struct e05_protocol *p,uint8_t flags,uint8_t cmd,const uint8_t *b,size_t n)
{
    struct e05_state *s=&p->state;
    uint8_t ack[2]={cmd,0};
    int status=0;
    if(!s->authenticated){s->rejected++;return;}
    if(cmd==0xff)return;
    if(cmd!=0x60 && !s->bound) status=2;
    else switch(cmd){
    case 0x60:
        if(n!=13||b[0]!=0){status=1;break;}
        {
            /* Application revision reported to the desktop client. */
            static const uint8_t bind[]={0,'2','.','9','D','0','.','1','.','0',0,0,0,0,0,0};
            if(send_frame(p,0x61,bind,sizeof(bind))){status=4;break;}
            s->bound=1;s->revision++;
        }break;
    /* Experimental diagnostic extension, authenticated and bound only.
     * D0 status: version, implemented mask, hardware-verified mask,
     * pattern, raw inputs, debounced key, uptime/presses/echoes (LE32).
     * Implemented: display=1, shared keys=2, echo=4. Verified stays zero. */
    case 0xd0:
        if(n){status=1;break;}
        {
            uint8_t v[18]={1,7,0,s->display_pattern,s->button_raw,s->button_down};
            unsigned i;uint32_t values[3]={s->uptime_ms,s->button_presses,s->echo_count};
            for(i=0;i<12;i++)v[6+i]=(uint8_t)(values[i/4]>>(8*(i%4)));
            if(send_frame(p,cmd,v,sizeof(v)))status=4;
        }break;
    case 0xd1:
        if(n>64){status=1;break;}
        if(send_frame(p,cmd,b,n)){status=4;break;}
        s->echo_count++;break;
    case 0xd2:
        if(n!=1||b[0]>5){status=1;break;}
        s->display_pattern=b[0];s->revision++;break;
    case 2:
        if(n!=7||!valid_date(b)){status=1;break;}
        s->year=b[0]|((uint16_t)b[1]<<8);s->month=b[2];s->day=b[3];
        s->time_received=1;
        s->hour=b[4];s->minute=b[5];s->second=b[6];s->revision++;break;
    case 0x8e:
        if(n!=2||b[0]!=0||b[1]>1){status=1;break;}
        {
            uint8_t config[]={0,b[1],2,16,0,0,40,0,0};
            if(send_frame(p,0x8e,config,sizeof(config)))status=4;
        }break;
    case 0xe3:
        if(n<1||n>2||b[0]>15||(b[0]==15 && n!=2)||(b[0]!=15 && n!=1)) {status=1;break;}
        s->ai_state=b[0];if(n==2)s->model=b[1];s->revision++;break;
    case 0xe4:
        if(text_copy(s->transcript,sizeof(s->transcript),b,n)){status=1;break;}
        s->revision++;break;
    case 0xe5:
        if(text_copy(s->reply,sizeof(s->reply),b,n)){status=1;break;}
        s->revision++;break;
    default:status=3;break; /* OTA, flash erase/write and unknown commands unsupported. */
    }
    if(status)s->rejected++;else s->accepted++;
    if(flags&2){ack[1]=status;send_frame(p,0xff,ack,2);}
}

void e05_protocol_init(struct e05_protocol *p,e05_tx_fn fn,void *ctx)
{
    memset(p,0,sizeof(*p));p->tx=fn;p->context=ctx;
}
void e05_protocol_auth(struct e05_protocol *p,int authenticated)
{
    if(p->state.authenticated==!!authenticated)return;
    if(!authenticated){e05_tx_fn fn=p->tx;void *ctx=p->context;e05_protocol_init(p,fn,ctx);}
    p->state.authenticated=!!authenticated;p->state.revision++;
}
void e05_protocol_feed(struct e05_protocol *p,const uint8_t *b,size_t n)
{
    size_t count,i;uint8_t sum;
    if(!p->state.authenticated){p->used=0;p->state.rejected++;return;}
    while(n--){
        if(!p->used && *b!=0x9e){b++;continue;}
        p->rx[p->used++]=*b++;
        while(p->used>=6){
            count=6+p->rx[4]+((size_t)p->rx[5]<<8);
            if(count>sizeof(p->rx))goto discard;
            if(p->used<count)break;
            sum=0;for(i=2;i<count;i++)sum+=p->rx[i];
            if(sum!=p->rx[1])goto discard;
            handle(p,p->rx[2],p->rx[3],p->rx+6,count-6);
            memmove(p->rx,p->rx+count,p->used-count);p->used-=count;continue;
        discard:
            p->state.rejected++;
            for(i=1;i<p->used && p->rx[i]!=0x9e;i++);
            memmove(p->rx,p->rx+i,p->used-i);p->used-=i;
        }
    }
}
