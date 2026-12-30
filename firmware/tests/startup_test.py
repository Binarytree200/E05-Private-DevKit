from pathlib import Path
import subprocess,sys,tempfile
if len(sys.argv) != 2:
    raise SystemExit("请传入这次的 E05_RUN 构建目录。")
root=Path(sys.argv[1])
s=(root/'SDK/apps/watch/mode/power_on/power_on.c').read_text();a=s.index('static int app_poweron_init()');b=s.index('static void app_poweron_exit()',a);fn=s[a:b]
prefix='''#include <assert.h>
#include <stddef.h>
#define log_info(...) ((void)0)
#define log_error(...) ((void)0)
#define APP_MSG_ENTER_MODE 1
#define APP_MODE_POWERON 2
static struct {int play_poweron_tone;} app_var={1};
static int tones,started;
static struct {const char *power_on;} tones_table={"absent-resource"};
static void power_on_ui_enter(void){}
static void app_send_message(int a,int b){}
static void poweron_task_start(void){started++;}
static int poweron_tone_play_end_callback(void){return 0;}
static void e05_diag_mark(unsigned v){}
static void *get_tone_files(void);
#define get_tone_files() (&tones_table)
static int play_tone_file_callback(const char *p,void *v,void *cb){tones++;return 0;}
'''
with tempfile.TemporaryDirectory() as d:
 p=Path(d)/'test.c';p.write_text(prefix+fn+'\nint main(void){app_poweron_init();return tones==0 && started==1?0:1;}\n');exe=Path(d)/'test';subprocess.run(['cc','-w',str(p),'-o',str(exe)],check=True);r=subprocess.run([str(exe)])
print('PASS' if r.returncode==0 else 'FAIL: startup uses unavailable tone and waits for callback')
raise SystemExit(r.returncode)
