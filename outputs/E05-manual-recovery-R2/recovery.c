/* E05 experimental manual recovery R2. No Flash writes.
 * Decision precedes application entry. USB alone, WDT and software resets
 * do not request rescue. PINR register sequence follows BR35 SDK pinr v3.
 * PC10 pin mapping must still be verified on this unit with the RAM test.
 */
typedef unsigned int u32;
typedef unsigned char u8;
#ifdef HOST_TEST
extern volatile u32 test_p33[256],test_gpio[5];
extern void test_alias(u32 addr,u8 value);
#define P33 test_p33
#define GPIO test_gpio
#define ALIAS(a,v) test_alias((a),(v))
#define SYNC() ((void)0)
#else
#define P33 ((volatile u32 *)0xf2c000)
#define GPIO ((volatile u32 *)0xfd3200)
#define ALIAS(a,v) (*(volatile u8 *)(a)=(v))
#define SYNC() __asm__ volatile("csync")
#endif
static __attribute__((always_inline)) inline int manual_request(u32 usb,u32 domain,u32 cause)
{
    return (usb&4u) && (domain&8u) && (cause&2u);
}
static __attribute__((always_inline)) inline int held_key(void)
{
    for(u32 n=0;n<128;n++){
#ifdef HOST_TEST
        extern u32 test_key_input(void);
        if(test_key_input()&0xc00u)return 0;
#else
        if(GPIO[0]&0xc00u)return 0;
#endif
        for(u32 delay=0;delay<256;delay++){
#ifndef HOST_TEST
            __asm__ volatile("nop");
#endif
        }
    }
    return 1;
}
static __attribute__((always_inline)) inline int recovery_requested(u32 usb,u32 domain,u32 cause)
{
    return (usb&4u) && (manual_request(usb,domain,cause) || held_key());
}
static __attribute__((always_inline)) inline void arm_manual_reset(void)
{
    /* PC10=GPIO 42 => Gpio_to_imap = 10+24 = 34.
     * 8 seconds => encoded time 3; active low; reset on release => 0x33.
     * Use SDK PORT_KEEP_STATE: preserve direction, input buffers and pulls.
     * SDK aliases access P3_PINR_SAFE; these are not Flash/OTP writes.
     */
    P33[0x80]=0;
    ALIAS(0xf2c608,0xfb);SYNC();
    P33[0xc0]=34;
    P33[0x80]=0x33;
    ALIAS(0xf2ca08,1);SYNC();
    ALIAS(0xf2c608,0xfd);SYNC();
}
#ifndef HOST_TEST
static __attribute__((always_inline,noreturn)) inline void enter_rom(void)
{
    __asm__ volatile("cli");
    ((void (*)(u32))0xffe04)(2);
    SYNC();*(volatile u8 *)0xf27ece=0;
    P33[0xa0]=(P33[0xa0]&0xff7u)|8u;
    for(;;)__asm__ volatile("nop");
}
#ifdef RAM_ARM_PROBE
/* Returns to ROM; saves observations in ordinary RAM only. */
__attribute__((section(".text.entry"),used))
void e05_arm_probe(void *parameters)
{
    (void)parameters;
    volatile u32 *out=(volatile u32 *)0x103000;
    out[0]=0;out[1]=P33[0x11];out[2]=P33[0x8e];out[3]=P33[0x8f];
    out[4]=P33[0x80];out[5]=P33[0xc0];out[6]=GPIO[0];out[7]=P33[0x1a];
    if(!(GPIO[0]&0x400u) || ((out[4]&1u) && out[5]!=34u)){out[0]=0x52314e4f;return;}
    arm_manual_reset();
    out[8]=P33[0x80];out[9]=P33[0xc0];out[10]=GPIO[0];
    out[11]=GPIO[2];out[12]=GPIO[3];out[13]=GPIO[4];out[14]=P33[0x82];
    u32 sum=0;for(u32 i=1;i<15;i++)sum^=out[i];out[15]=sum;out[0]=0x52314152;
}
#else
__attribute__((section(".text.entry"),used))
u32 e05_boot_entry(void)
{
    u32 usb=P33[0x1a],domain=P33[0x11],cause=P33[0x8e];
    if(recovery_requested(usb,domain,cause))enter_rom();
    arm_manual_reset();
    return 0x1036e0;
}
#endif
#endif
