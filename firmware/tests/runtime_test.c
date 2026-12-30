#include <stdio.h>
#include "../src/e05_diag.c"
#include "../src/e05_runtime.c"
int main(void){
 uint8_t bind[]={0x9e,0x6f,2,0x60,13,0,0,0,0,0,0,0,0,0,0,0,0,0,0};
 uint8_t c[]={1,0},b[2];struct e05_state state;
 e05_init();e05_connected(0); /* HCI handle zero must remain valid. */
 e05_att_write((void*)1,0,0x19,0,0,c,2);
 e05_att_write((void*)1,0,0x1b,0,0,bind,sizeof(bind));pump(NULL);assert(sent_n==0);
 authenticated=1;
 e05_att_write((void*)1,1,0x1b,0,0,bind,sizeof(bind));pump(NULL);assert(sent_n==0);
 e05_att_write((void*)1,0,0x1b,1,0,bind,sizeof(bind));pump(NULL);assert(sent_n==0);
 e05_att_write((void*)1,0,0x1b,0,0,bind,sizeof(bind));e05_snapshot(&state);assert(state.bound);
 blocked=1;pump(NULL);assert(sent_n==0);blocked=0;pump(NULL);assert(sent_n==20);pump(NULL);assert(sent_n==30);
 assert(e05_att_read(0,0x19,0,NULL,0)==2);assert(e05_att_read(0,0x19,1,b,2)==1&&b[0]==0);assert(e05_att_read(0,0x19,2,b,2)==0);
 e05_att_write((void*)1,0,0x1b,0,0,bind,5);assert(protocol.used==5);fake_ms=2001;pump(NULL);assert(protocol.used==0);
 e05_att_write((void*)1,0,0x1b,0,0,bind,sizeof(bind));e05_disconnected(0);pump(NULL);assert(sent_n==30);
 e05_connected(2);e05_snapshot(&state);assert(!state.bound && !state.reply[0]);
 mock_gpio=0;fake_ms=2100;pump(NULL);fake_ms=2130;pump(NULL);assert(!protocol.state.button_down);
 mock_gpio=3;fake_ms=2140;pump(NULL);mock_gpio=0;fake_ms=2200;pump(NULL);
 fake_ms=2260;pump(NULL);assert(protocol.state.button_down && protocol.state.button_presses==1);
 fake_ms=2300;pump(NULL);assert(protocol.state.button_presses==1);
 mock_gpio=3;fake_ms=2400;pump(NULL);fake_ms=2460;pump(NULL);assert(!protocol.state.button_down);
 struct e05_face_state view;
 e05_face_snapshot(&view); assert(view.diagnostics && !view.synced);
 mock_gpio=0; fake_ms=2600; pump(NULL); fake_ms=2670; pump(NULL);
 mock_gpio=3; fake_ms=4500; pump(NULL); fake_ms=4570; pump(NULL);
 e05_face_snapshot(&view); assert(view.diagnostics); /* long hold does not navigate */
 e05_att_write((void*)1,2,0x1b,0,0,bind,sizeof(bind));
 uint8_t time_frame[]={0x9e,0,0,2,7,0,0xea,7,12,11,23,59,59};
 for(unsigned i=2;i<sizeof(time_frame);i++) time_frame[1]+=time_frame[i];
 fake_ms=0xffffff00; e05_att_write((void*)1,2,0x1b,0,0,time_frame,sizeof(time_frame));
 e05_face_snapshot(&view); assert(view.synced && view.seconds==86399);
 e05_disconnected(2); fake_ms+=1250; pump(NULL);
 e05_face_snapshot(&view); assert(view.synced && view.seconds==0 && view.diagnostics);
 mock_gpio=0; fake_ms+=100; pump(NULL); fake_ms+=70; pump(NULL);
 mock_gpio=3; fake_ms+=70; pump(NULL); fake_ms+=70; pump(NULL);
 e05_face_snapshot(&view); assert(!view.diagnostics);
 puts("PASS: debounced page navigation, long hold, time sync, midnight and timer wrap, offline clock, BLE transport"); return 0;
}
