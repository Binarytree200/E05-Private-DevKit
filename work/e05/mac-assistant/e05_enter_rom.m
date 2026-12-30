#import <Foundation/Foundation.h>
#import <IOUSBHost/IOUSBHost.h>
#include <IOKit/IOKitLib.h>
#include <stdio.h>
#include <unistd.h>
#include <time.h>
#include <sys/stat.h>
#include <sys/file.h>
#include <fcntl.h>

// One source-grounded MODE CHANGE, not a firmware dump or a flash write tool.
// SDK msd_upgrade.c: FC/FD/FB in application mode may set a boot tag and reset.
// jl-uboot-tool: FC0A (online-device query) is its application-to-UBOOT trigger.
// Post-transition: standard SCSI INQUIRY only. Before transition, REQUEST SENSE
// is permitted to explain a rejected FC0A; clearing a pipe halt drains its CSW.
static uint32_t wantedLocation, tag = 0xe0510000;
static uint64_t selectedRegistryID;
static BOOL enterRequestSent=NO;
static NSString *operationDirectory;
static uid_t ownerUID;static gid_t ownerGID;
static int64_t number(io_registry_entry_t s, CFStringRef k) {
 CFTypeRef v=IORegistryEntryCreateCFProperty(s,k,NULL,0);int64_t n=-1;
 if(v){if(CFGetTypeID(v)==CFNumberGetTypeID())CFNumberGetValue(v,kCFNumberSInt64Type,&n);CFRelease(v);}return n;
}
static BOOL normalTarget(io_registry_entry_t s) {
 uint64_t rid=0;IORegistryEntryGetRegistryEntryID(s,&rid);if(rid!=selectedRegistryID)return NO;
 if(number(s,CFSTR("idVendor"))!=0x3654 || number(s,CFSTR("idProduct"))!=0x4b55)return NO;
 CFTypeRef v=IORegistryEntryCreateCFProperty(s,CFSTR("USB Serial Number"),NULL,0);
 BOOL yes=v && CFGetTypeID(v)==CFStringGetTypeID() && CFStringGetLength((CFStringRef)v)>0;
 if(v)CFRelease(v);return yes;
}
static BOOL romTarget(io_registry_entry_t s) {
 return wantedLocation && number(s,CFSTR("locationID"))==wantedLocation &&
        number(s,CFSTR("idVendor"))==0x4c4a && number(s,CFSTR("idProduct"))==0x2942;
}
static void errorAt(const char *stage,NSError *e) {
 printf("%s domain=%s code=0x%08x info=%s\n",stage,e.domain.UTF8String,(unsigned)e.code,e.userInfo.description.UTF8String);
}
static void le32(uint8_t *p,uint32_t v){for(int i=0;i<4;i++)p[i]=(v>>(8*i))&255;}
static uint32_t rd32(const uint8_t *p){return (uint32_t)p[0]|(uint32_t)p[1]<<8|(uint32_t)p[2]<<16|(uint32_t)p[3]<<24;}

static BOOL queryAllowed(const uint8_t *c,int clen,int n,BOOL switchAllowed){
 const uint8_t inquiry[6]={0x12,0,0,0,36,0},sense[6]={3,0,0,0,18,0};
 if(clen==6)return (n==36&&!memcmp(c,inquiry,6)) || (n==18&&!memcmp(c,sense,6));
 uint8_t enter[16];memset(enter,255,16);enter[0]=0xfc;enter[1]=0x0a;
 return clen==16 && n==16 && switchAllowed && !enterRequestSent && !memcmp(c,enter,16);
}
static int query(IOUSBHostPipe *out,IOUSBHostPipe *in,const uint8_t *cdb,int clen,int n,BOOL switchAllowed,NSMutableData **response) {

 if(!queryAllowed(cdb,clen,n,switchAllowed)){puts("COMMAND_NOT_ALLOWED");return -99;}
 if(clen==16)enterRequestSent=YES;
 NSMutableData *cbw=[NSMutableData dataWithLength:31];uint8_t *p=cbw.mutableBytes;
 memcpy(p,"USBC",4);le32(p+4,++tag);le32(p+8,n);p[12]=0x80;p[14]=clen;memcpy(p+15,cdb,clen);
 printf("SEND cdb=");for(int i=0;i<clen;i++)printf("%02x",cdb[i]);printf(" expected_bytes=%d\n",n);
 NSError *e=nil;NSUInteger done=0;
 if(![out sendIORequestWithData:cbw bytesTransferred:&done completionTimeout:2 error:&e] || done!=31){errorAt("CBW_FAILED",e);return -1;}
 NSMutableData *data=[NSMutableData dataWithLength:n],*csw=[NSMutableData dataWithLength:13];NSUInteger bytes=0;
 if(![in sendIORequestWithData:data bytesTransferred:&bytes completionTimeout:2 error:&e]){
  errorAt("DATA_FAILED",e);
  // USBHost/legacy STALL constants; never treat removal or a timeout as a halt.
  if((uint32_t)e.code!=0xe0005000 && (uint32_t)e.code!=0xe000404f)return -2;
  e=nil;if(![in clearStallWithError:&e]){errorAt("CLEAR_HALT_FAILED",e);return -2;}
  puts("DATA_HALT_CLEARED_READING_CSW");bytes=0;
 }
 if(bytes==13 && !memcmp(data.bytes,"USBS",4)){memcpy(csw.mutableBytes,data.bytes,13);done=13;bytes=0;}
 else if(![in sendIORequestWithData:csw bytesTransferred:&done completionTimeout:2 error:&e]){errorAt("CSW_FAILED",e);return -3;}
 const uint8_t *s=csw.bytes;
 if(done!=13 || memcmp(s,"USBS",4) || rd32(s+4)!=tag){puts("INVALID_CSW");return -4;}
 data.length=bytes;if(response)*response=data;
 printf("REPLY status=%u residue=%u bytes=%lu data=",s[12],rd32(s+8),(unsigned long)bytes);
 for(NSUInteger i=0;i<bytes;i++)printf("%02x",((const uint8_t *)data.bytes)[i]);puts("");return s[12];
}
static BOOL endpoints(const IOUSBConfigurationDescriptor *cfg,int iface,uint8_t *in,uint8_t *out) {
 if(!cfg)return NO;const uint8_t *p=(const uint8_t *)cfg;unsigned len=p[2]|p[3]<<8;BOOL selected=NO;
 for(unsigned o=0;o+2<=len;){unsigned n=p[o];if(n<2 || o+n>len)return NO;
  if(p[o+1]==4 && n>=9)selected=p[o+2]==iface && p[o+3]==0 && p[o+5]==8;
  if(selected && p[o+1]==5 && n>=7 && (p[o+3]&3)==2){if(p[o+2]&128)*in=p[o+2];else *out=p[o+2];}
  o+=n;
 }return *in && *out;
}
static int inspect(io_service_t svc,BOOL enterMode) {
 NSError *e=nil;IOUSBHostDevice *dev=[[IOUSBHostDevice alloc] initWithIOService:svc options:IOUSBHostObjectInitOptionsDeviceCapture queue:nil error:&e interestHandler:nil];
 if(!dev){errorAt("CAPTURE_FAILED",e);return 3;}puts("CAPTURE_OK");
 IOUSBHostInterface *iface=nil;int result=4;
 @try {
  const IOUSBConfigurationDescriptor *cfg=dev.configurationDescriptor;
  if(!cfg){if(![dev configureWithValue:1 matchInterfaces:NO error:&e]){errorAt("CONFIG_FAILED",e);return 4;}cfg=dev.configurationDescriptor;}
  int ifaceNumber=-1;
  for(int attempt=0;attempt<6 && !iface;attempt++){
   io_iterator_t it=0;IORegistryEntryCreateIterator(dev.ioService,kIOServicePlane,kIORegistryIterateRecursively,&it);io_registry_entry_t x;
   while((x=IOIteratorNext(it))){
    if(IOObjectConformsTo(x,"IOUSBHostInterface") && number(x,CFSTR("bInterfaceClass"))==8){
     ifaceNumber=(int)number(x,CFSTR("bInterfaceNumber"));
     iface=[[IOUSBHostInterface alloc] initWithIOService:x options:IOUSBHostObjectInitOptionsNone queue:nil error:&e interestHandler:nil];
     if(!iface)errorAt("INTERFACE_FAILED",e);IOObjectRelease(x);break;
    }IOObjectRelease(x);
   }IOObjectRelease(it);if(!iface)usleep(100000);
  }
  if(!iface)return 5;uint8_t inAddr=0,outAddr=0;
  if(!endpoints(cfg,ifaceNumber,&inAddr,&outAddr)){puts("NO_BULK_ENDPOINTS");return 6;}
  printf("INTERFACE_OPEN_OK interface=%d in=0x%02x out=0x%02x\n",ifaceNumber,inAddr,outAddr);
  IOUSBHostPipe *in=[iface copyPipeWithAddress:inAddr error:&e],*out=[iface copyPipeWithAddress:outAddr error:&e];
  if(!in || !out){errorAt("PIPE_FAILED",e);return 6;}
  uint8_t inquiry[6]={0x12,0,0,0,36,0};NSMutableData *data=nil;
  if(query(out,in,inquiry,6,36,NO,&data)!=0 || data.length!=36)return 7;
  const uint8_t *b=data.bytes;printf("IDENTITY vendor=%.8s product=%.16s revision=%.4s\n",b+8,b+16,b+32);
  if(memcmp(b+8,"BR35",4)){puts("UNEXPECTED_CPU_FAMILY_STOP");return 8;}
  if(enterMode){
   if(memcmp(b+16,"UDISK",5)){puts("UNEXPECTED_APPLICATION_PRODUCT_STOP");return 8;}
   uint8_t cdb[16];memset(cdb,0xff,16);cdb[0]=0xfc;cdb[1]=0x0a;
   puts("ENTER_ROM_REQUEST_ONCE: source-grounded FC0A; may reset badge; no flash write/erase or RAM loader.");
   int r=query(out,in,cdb,16,16,YES,&data);printf("ENTER_REQUEST_TRANSPORT_RESULT=%d (disconnect is possible; watch USB identity next)\n",r);
   if(r>0){
    uint8_t sense[6]={3,0,0,0,18,0};NSMutableData *sd=nil;
    int sr=query(out,in,sense,6,18,NO,&sd);
    if(!sr && sd.length>=14){const uint8_t *s=sd.bytes;printf("REQUEST_SENSE key=%u ASC=0x%02x ASCQ=0x%02x\n",s[2]&15,s[12],s[13]);}
   }
   result=0;
  }else{
   if(memcmp(b+16,"UBOOT",5)){puts("ROM_PRODUCT_NOT_CONFIRMED");return 9;}
   puts("ROM_IDENTITY_CONFIRMED: no memory reads, RAM upload, flash write, or erase were performed.");result=0;
  }
 } @catch(NSException *x){printf("FRAMEWORK_EXCEPTION %s %s\n",x.name.UTF8String,x.reason.UTF8String);result=10;}
 @finally{if(iface)[iface destroy];[dev destroy];puts("CAPTURE_RELEASED_DRIVER_REMATCH_REQUESTED");}
 return result;
}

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
