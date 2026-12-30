#include "e05_protocol.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
static struct e05_protocol p;
static uint8_t last[80];static size_t last_n;static unsigned tx_count;
static int fail_tx;
static int tx(void *ctx,const uint8_t *data,size_t n){if(fail_tx)return -1;assert(n<=sizeof(last));memcpy(last,data,n);last_n=n;tx_count++;return 0;}
static size_t packet(uint8_t *out,uint8_t cmd,const void *data,size_t n,uint8_t flags){size_t i;out[0]=0x9e;out[1]=0;out[2]=flags;out[3]=cmd;out[4]=n;out[5]=n>>8;if(n)memcpy(out+6,data,n);for(i=2;i<n+6;i++)out[1]+=out[i];return n+6;}
static void send(uint8_t cmd,const void *b,size_t n,size_t split){uint8_t out[E05_RX_MAX+6];size_t len=packet(out,cmd,b,n,2),i;for(i=0;i<len;i+=split)e05_protocol_feed(&p,out+i,len-i<split?len-i:split);}
static void bind(void){uint8_t b[13]={0};send(0x60,b,13,1);assert(p.state.bound);}
int main(void){
 uint8_t binddata[13]={0},bytes[E05_RX_MAX],f[4102],joined[100];size_t n,i;uint32_t before;
 e05_protocol_init(&p,tx,0);send(0x60,binddata,13,20);assert(!p.state.bound && tx_count==0);
 e05_protocol_auth(&p,1);fail_tx=1;send(0x60,binddata,13,20);assert(!p.state.bound);fail_tx=0;
 bind();assert(last[3]==0xff && last[6]==0x60 && last[7]==0);
 send(0x8e,"\0\1",2,1);assert(last_n==8 && last[7]==0);
 send(2,"\352\007\014\003\027\073\073",7,2);assert(p.state.year==2026 && p.state.hour==23);
 before=p.state.revision;send(2,"\352\007\002\035\027\073\073",7,20);assert(p.state.revision==before && last[7]==1);
 send(0xe4,"hello",5,3);assert(!strcmp(p.state.transcript,"hello"));
 send(0xe5,"\344\275\240\345\245\275",6,1);assert(strlen(p.state.reply)==6);
 before=p.state.revision;send(0xe5,"\300\200",2,1);send(0xe5,"\355\240\200",3,2);send(0xe5,"\364\220\200\200",4,2);send(0xe5,"\344\275",2,2);send(0xe5,"a\0b",3,2);assert(p.state.revision==before);
 memset(bytes,'x',sizeof(bytes));send(0xe5,bytes,1800,20);assert(strlen(p.state.reply)==1800);before=p.state.revision;send(0xe5,bytes,1801,20);assert(p.state.revision==before);
 send(0xd3,bytes,4096,17);assert(last[7]==3);
 /* Recover from invalid lengths and bad checksum followed by a valid packet. */
 e05_protocol_feed(&p,(uint8_t[]){0x9e,0,0,0,0xff,0xff},6);
 n=packet(f,0xe3,"\5",1,2);f[1]^=1;e05_protocol_feed(&p,f,n);f[1]^=1;e05_protocol_feed(&p,f,n);assert(p.state.ai_state==5);
 n=packet(joined,0xe3,"\7",1,2);n+=packet(joined+n,0xe3,"\4",1,2);e05_protocol_feed(&p,joined,n);assert(p.state.ai_state==4);
 e05_protocol_auth(&p,0);assert(!p.used && !p.state.bound && !p.state.reply[0]);e05_protocol_auth(&p,1);send(0xe3,"\7",1,20);assert(p.state.ai_state==0 && last[7]==2);bind();
 /* Diagnostic commands must preserve exact echo bytes and report no hardware verification. */
 n=packet(f,0xd0,NULL,0,0);e05_protocol_feed(&p,f,n);assert(last_n==24 && last[6]==1 && last[7]==7 && last[8]==0);
 for(i=0;i<64;i++)bytes[i]=(uint8_t)i;
 n=packet(f,0xd1,bytes,64,0);e05_protocol_feed(&p,f,n);assert(last_n==70 && !memcmp(last+6,bytes,64) && p.state.echo_count==1);
 send(0xd1,bytes,65,1);assert(last[7]==1 && p.state.echo_count==1);
 fail_tx=1;send(0xd1,bytes,64,1);fail_tx=0;assert(p.state.echo_count==1);
 send(0xd2,"\5",1,1);assert(p.state.display_pattern==5);
 send(0xd2,"\6",1,1);assert(last[7]==1 && p.state.display_pattern==5);
 e05_protocol_auth(&p,0);e05_protocol_auth(&p,1);send(0xd2,"\1",1,1);assert(last[7]==2 && !p.state.display_pattern);
 /* Deterministic malformed-input stress; ASan+UBSan check bounds/undefined behavior. */
 {uint32_t seed=0x12345678;for(i=0;i<200000;i++){seed=seed*1664525u+1013904223u;uint8_t b=seed>>24;e05_protocol_feed(&p,&b,1);if(i%4096==0){e05_protocol_auth(&p,0);e05_protocol_auth(&p,1);}}}
 printf("PASS: auth/bind, fragmentation, multi-frame, UTF-8, limits, calendar, command rejection, reset, 200000 malformed bytes\n");return 0;
}
