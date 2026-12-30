#include <assert.h>
#include <stdio.h>
#define HOST_TEST
#include "recovery.c"
volatile u32 test_p33[256],test_gpio[5];
static unsigned reads,release_at,aliases;static u32 input;
u32 test_key_input(void){return reads++==release_at?0xfff:input;}
void test_alias(u32 a,u8 v){
 static const u32 addr[]={0xf2c608,0xf2ca08,0xf2c608};static const u8 val[]={0xfb,1,0xfd};
 assert(aliases<3 && a==addr[aliases] && v==val[aliases]);aliases++;
 if(a==0xf2ca08)test_p33[0x82]|=v;else test_p33[0x82]&=v;
}
int main(void){
 unsigned count=0;
 for(u32 usb=0;usb<8;usb++)for(u32 domain=0;domain<16;domain++)for(u32 cause=0;cause<256;cause++){
  for(unsigned scenario=0;scenario<4;scenario++){
   reads=0;release_at=scenario==3?17:~0u;input=scenario==0?0xfff:scenario==1?0x3ff:scenario==2?0x7ff:0x3ff;
   int physical=scenario==1;
   int want=((usb&4)!=0) && ((((domain&8)!=0)&&((cause&2)!=0))||physical);
   assert(recovery_requested(usb,domain,cause)==want);assert(reads<=128);
   if(!(usb&4)||((domain&8)&&(cause&2)))assert(reads==0);
   count++;
  }
 }
 for(unsigned i=0;i<256;i++)test_p33[i]=0x5000+i;
 for(unsigned i=0;i<5;i++)test_gpio[i]=0x6000+i;
 arm_manual_reset();assert(aliases==3);
 for(unsigned i=0;i<256;i++)assert(test_p33[i]==(i==0x80?0x33:i==0xc0?34:i==0x82?(((0x5000+i)&0xfb)|1)&0xfd:0x5000+i));
 for(unsigned i=0;i<5;i++)assert(test_gpio[i]==0x6000+i);
 printf("R2_POLICY_PASSED cases=%u; USB gating, manual reset, held key, bounce rejection, watchdog-alone rejection; unrelated registers preserved\n",count);
}
