#!/usr/bin/env python3
"""Adapt the hardware-tested app-to-ROM command to the GUI's exact device context."""
from pathlib import Path

WORK = Path(__file__).resolve().parent
ROOT = WORK.parents[2]
source = (ROOT / "outputs/E05-USB-readonly-check/e05_rom_mode_probe.m").read_text()


def replace(old: str, new: str) -> None:
    global source
    if old not in source:
        raise RuntimeError(f"missing source fragment: {old[:100]}")
    source = source.replace(old, new)


replace(
    "#include <time.h>",
    "#include <time.h>\n#include <sys/stat.h>\n#include <sys/file.h>\n#include <fcntl.h>",
)
replace(
    "static uint32_t wantedLocation, tag = 0xe0510000;",
    "static uint32_t wantedLocation, tag = 0xe0510000;\nstatic uint64_t selectedRegistryID;\n"
    "static BOOL enterRequestSent=NO;\nstatic NSString *operationDirectory;\nstatic uid_t ownerUID;static gid_t ownerGID;",
)
replace(
    "static BOOL normalTarget(io_registry_entry_t s) {",
    "static BOOL normalTarget(io_registry_entry_t s) {\n"
    " uint64_t rid=0;IORegistryEntryGetRegistryEntryID(s,&rid);if(rid!=selectedRegistryID)return NO;",
)
replace(
    ' BOOL yes=v && CFEqual(v,CFSTR("E05_TEMPLATE_SERIAL"));if(v)CFRelease(v);return yes;',
    ' BOOL yes=v && CFGetTypeID(v)==CFStringGetTypeID() && CFStringGetLength((CFStringRef)v)>0;\n'
    ' if(v)CFRelease(v);return yes;',
)
start = source.index("static int query(")
source = source[:start] + r"""
static BOOL queryAllowed(const uint8_t *c,int clen,int n,BOOL switchAllowed){
 const uint8_t inquiry[6]={0x12,0,0,0,36,0},sense[6]={3,0,0,0,18,0};
 if(clen==6)return (n==36&&!memcmp(c,inquiry,6)) || (n==18&&!memcmp(c,sense,6));
 uint8_t enter[16];memset(enter,255,16);enter[0]=0xfc;enter[1]=0x0a;
 return clen==16 && n==16 && switchAllowed && !enterRequestSent && !memcmp(c,enter,16);
}
""" + source[start:]
start = source.index(" BOOL inquiry=", source.index("static int query("))
end = source.index(" NSMutableData *cbw=", start)
source = source[:start] + r"""
 if(!queryAllowed(cdb,clen,n,switchAllowed)){puts("COMMAND_NOT_ALLOWED");return -99;}
 if(clen==16)enterRequestSent=YES;
""" + source[end:]
start = source.index("int main(int argc,const char **argv)")
source = source[:start] + r"""
static int finishMode(int result,BOOL complete){
 NSDictionary *record=@{@"operation":@"enter-rom",@"complete":@(complete),@"exit_code":@(result),
  @"phase":complete?@"rom-confirmed":@"mode-switch-incomplete",@"flash_write_commands_sent":@0,
  @"flash_erase_commands_sent":@0,@"ram_upload_commands_sent":@0,@"mode_requests_sent":@(enterRequestSent?1:0),
  @"normal_usb_registry_id":@(selectedRegistryID),@"usb_location":@(wantedLocation)};
 NSData *data=[NSJSONSerialization dataWithJSONObject:record options:NSJSONWritingPrettyPrinted error:NULL];
 NSString *path=[operationDirectory stringByAppendingPathComponent:@"manifest.json"];
 if(![data writeToFile:path atomically:YES]){puts("MODE_MANIFEST_SAVE_FAILED");return 2;}
 chmod(path.fileSystemRepresentation,0600);chown(path.fileSystemRepresentation,ownerUID,ownerGID);
 return result;
}
static int selfCheckMode(void){
 unsigned checks=0;uint8_t c[16];
 #define CHECK(x) do{checks++;if(!(x)){printf("MODE_GUARD_FAILED line=%d\n",__LINE__);return 2;}}while(0)
 const uint8_t iq[6]={0x12,0,0,0,36,0},sense[6]={3,0,0,0,18,0};
 CHECK(queryAllowed(iq,6,36,NO));CHECK(queryAllowed(sense,6,18,NO));
 for(unsigned op=0;op<65536;op++){
  memset(c,255,16);c[0]=op>>8;c[1]=op;
  CHECK(queryAllowed(c,16,16,YES)==(op==0xfc0a));
 }
 memset(c,255,16);c[0]=0xfc;c[1]=0x0a;
 CHECK(!queryAllowed(c,16,16,NO));CHECK(!queryAllowed(c,16,256,YES));
 enterRequestSent=YES;CHECK(!queryAllowed(c,16,16,YES));enterRequestSent=NO;
 memcpy(c,iq,6);c[2]=1;CHECK(!queryAllowed(c,6,36,NO));
 printf("MODE_SELF_CHECK_PASSED checks=%u; inquiry_sense_and_one_FC0A_only; no_RAM_or_Flash_commands\n",checks);
 return 0;
 #undef CHECK
}
int main(int argc,const char **argv){@autoreleasepool{
 setbuf(stdout,NULL);
 if(argc==2 && !strcmp(argv[1],"--self-check"))return selfCheckMode();
 if(argc!=2 || strcmp(argv[1],"--enter-rom-once")){puts("EXPLICIT_MODE_SWITCH_REQUIRED");return 2;}
 if(geteuid()!=0){puts("ROOT_REQUIRED");return 2;}
 const char *uid=getenv("SUDO_UID"),*gid=getenv("SUDO_GID"),*out=getenv("E05_OPERATION_DIR"),*registry=getenv("E05_USB_REGISTRY_ID");
 if(!uid || !gid || !out || !registry || atoi(uid)<=0){puts("USER_AND_OUTPUT_CONTEXT_REQUIRED");return 2;}
 char *end=NULL;selectedRegistryID=strtoull(registry,&end,10);
 if(!selectedRegistryID || !end || *end){puts("EXACT_DEVICE_SELECTION_REQUIRED");return 2;}
 int lockfd=open("/var/run/e05-r2-flash.lock",O_CREAT|O_NOFOLLOW|O_RDWR,0600);
 if(lockfd<0 || flock(lockfd,LOCK_EX|LOCK_NB)){puts("ANOTHER_OPERATION_IS_RUNNING");if(lockfd>=0)close(lockfd);return 32;}
 ownerUID=(uid_t)atoi(uid);ownerGID=(gid_t)atoi(gid);operationDirectory=@(out);
 BOOL isDir=NO;if(![[NSFileManager defaultManager] fileExistsAtPath:operationDirectory isDirectory:&isDir] || !isDir)return 2;
 umask(077);puts("READY: switch exact normal E05 to ROM once; no Flash writes/erase; no RAM loader");
 time_t until=time(NULL)+12;BOOL sent=NO;
 while(time(NULL)<until){
  io_iterator_t it=0;IOServiceGetMatchingServices(kIOMainPortDefault,IOServiceMatching("IOUSBHostDevice"),&it);io_service_t s;
  while((s=IOIteratorNext(it))){
   if(!sent && normalTarget(s)){
    wantedLocation=(uint32_t)number(s,CFSTR("locationID"));
    printf("NORMAL_TARGET_MATCHED registry=%llu location=%u; sending one FC0A mode request\n",(unsigned long long)selectedRegistryID,wantedLocation);
    int r=inspect(s,YES);IOObjectRelease(s);IOObjectRelease(it);it=0;
    if(r)return finishMode(r,NO);sent=YES;until=time(NULL)+12;break;
   }
   if(sent && romTarget(s)){
    puts("ROM_USB_ENUMERATED_SAME_PORT");int r=inspect(s,NO);
    IOObjectRelease(s);IOObjectRelease(it);
    if(!r)puts("MODE_SWITCH_VERIFIED; ROM inquiry passed; no Flash writes");
    return finishMode(r,r==0);
   }
   IOObjectRelease(s);
  }if(it)IOObjectRelease(it);usleep(50000);
 }
 puts("MODE_SWITCH_NO_ROM_CONFIRMED; stop without installing");
 return finishMode(sent?20:21,NO);
}}
"""
(WORK / "e05_enter_rom.m").write_text(source)
print(WORK / "e05_enter_rom.m")
