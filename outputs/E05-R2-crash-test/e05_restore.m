#import <Foundation/Foundation.h>
#import <IOUSBHost/IOUSBHost.h>
#include <IOKit/IOKitLib.h>
#include <CommonCrypto/CommonDigest.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <time.h>
#include "br35_payload.h"

// Install or restore one pinned application sector. Preserve installed button recovery,
// current resources/user data, OTP config and unit key. No boot erase permitted.
static const uint32_t RAM_BASE=0x102600, USB_LOCATION=0x02100000;
static const char *PAYLOAD_SHA="2355764286e19e56439e1683fd147d61ec079e89d5af336a38cccd19a222442e";
static const uint32_t IMAGE_SIZE=0x1000000, APP_START=0x2000, APP_END=0x3000, KEY_START=0xfff000;
static NSString *const IMAGE_PATH=@"__E05_LAB_ROOT__/outputs/E05-R2-crash-test/restore-current-app.reference.bin";
static NSString *const KEY_RESPONSE_PATH=@"__E05_LAB_ROOT__/outputs/E05-firmware-backup/factory-sample/chipkey-response.private.bin";
static NSString *const IMAGE_SHA=@"6c642f166532ed2d54646e5ac906b7a5a893212df8a979523ad2e6a705bb4e2f";
static uint32_t tag=0xe0520000,uploaded=0,flashSize=0;
static BOOL loaderRunning=NO,verified=NO,preflightVerified=NO,eraseConfirmed=NO;
static uint32_t activeSector=UINT32_MAX, activePage=UINT32_MAX;
static uint64_t eraseAttempted=0,eraseCompleted=0,programAttempted=0,programCompleted=0,programBytes=0;
static NSData *targetImage, *expectedKeyResponse, *originalImage, *bootReference;
static NSString *expectedResultSHA;
static BOOL ramVerified=NO;
static NSString *const BOOT_PATH=@"__E05_LAB_ROOT__/outputs/E05-manual-recovery-R2/manual-recovery-r2-candidate.bin";
static NSString *const BOOT_SHA=@"faba767553677a7d8c788873c3eed3e3b78adab2574a996bc6902a01aa1732ea";
static uid_t ownerUID;static gid_t ownerGID;
static NSString *outputDir;
static NSMutableDictionary *manifest;
static uint64_t commandCount;

static NSString *hexDigest(const unsigned char *b){NSMutableString *s=[NSMutableString string];for(int i=0;i<32;i++)[s appendFormat:@"%02x",b[i]];return s;}
static NSString *sha(const void *p,size_t n){unsigned char b[32];CC_SHA256(p,(CC_LONG)n,b);return hexDigest(b);}
static uint16_t crc16(const uint8_t *b,size_t n){uint16_t c=0;for(size_t i=0;i<n;i++){c^=(uint16_t)b[i]<<8;for(int j=0;j<8;j++)c=(uint16_t)((c<<1)^((c&0x8000)?0x1021:0));}return c;}
static void le32(uint8_t *p,uint32_t v){for(int i=0;i<4;i++)p[i]=(v>>(i*8))&255;}
static void be32(uint8_t *p,uint32_t v){for(int i=0;i<4;i++)p[i]=(v>>((3-i)*8))&255;}
static uint32_t rdLE(const uint8_t *p){return (uint32_t)p[0]|(uint32_t)p[1]<<8|(uint32_t)p[2]<<16|(uint32_t)p[3]<<24;}
static uint32_t rdBE(const uint8_t *p){return (uint32_t)p[0]<<24|(uint32_t)p[1]<<16|(uint32_t)p[2]<<8|p[3];}
static int64_t prop(io_registry_entry_t s,CFStringRef k){CFTypeRef v=IORegistryEntryCreateCFProperty(s,k,NULL,0);int64_t n=-1;if(v){if(CFGetTypeID(v)==CFNumberGetTypeID())CFNumberGetValue(v,kCFNumberSInt64Type,&n);CFRelease(v);}return n;}
static void err(const char *stage,NSError *e){printf("%s code=0x%08x info=%s\n",stage,(unsigned)e.code,e.userInfo.description.UTF8String);}
static NSString *path(NSString *name){return [outputDir stringByAppendingPathComponent:name];}
static void ownership(NSString *p){chmod(p.fileSystemRepresentation,0600);chown(p.fileSystemRepresentation,ownerUID,ownerGID);}
static void saveManifest(void){manifest[@"usb_command_count"]=@(commandCount);manifest[@"erase_commands_attempted"]=@(eraseAttempted);manifest[@"erase_commands_completed"]=@(eraseCompleted);manifest[@"flash_program_commands_attempted"]=@(programAttempted);manifest[@"flash_program_commands_completed"]=@(programCompleted);manifest[@"flash_program_bytes"]=@(programBytes);NSData *d=[NSJSONSerialization dataWithJSONObject:manifest options:NSJSONWritingPrettyPrinted error:nil];[d writeToFile:path(@"manifest.json") atomically:YES];ownership(path(@"manifest.json"));}
static void cdb16(uint8_t *c,uint16_t op){memset(c,255,16);c[0]=op>>8;c[1]=op&255;}
static BOOL writableSector(uint32_t addr){return addr>=APP_START && addr<APP_END && !(addr%4096);}
static BOOL allFF(const void *bytes,NSUInteger n){const uint8_t *p=bytes;for(NSUInteger i=0;i<n;i++)if(p[i]!=255)return NO;return YES;}

static BOOL allowed(const uint8_t *c,int clen,NSUInteger n,NSData *outData){
 if(clen==6)return !outData && c[1]==0 && c[2]==0 && c[3]==0 && c[5]==0 && ((c[0]==0x12&&c[4]==36&&n==36)||(c[0]==3&&c[4]==18&&n==18));
 if(clen!=16)return NO;
 uint16_t op=((uint16_t)c[0]<<8)|c[1];uint32_t addr=rdBE(c+2);unsigned len=(unsigned)c[6]<<8|c[7];
 if(op==0xfb06)return !loaderRunning && outData && n>0 && n<=512 && n==len && addr==RAM_BASE+uploaded && uploaded+n<=sizeof(br35_payload) && !memcmp(outData.bytes,br35_payload+uploaded,n) && ((unsigned)c[9]|(unsigned)c[10]<<8)==crc16(outData.bytes,n);
 if(op==0xfd07)return !loaderRunning && !outData && n>0 && n<=512 && n==len && addr>=RAM_BASE && addr-RAM_BASE<=uploaded && n<=uploaded-(addr-RAM_BASE);
 if(op==0xfb08)return ramVerified && !loaderRunning && !outData && uploaded==sizeof(br35_payload) && addr==RAM_BASE && len==0x0081 && n==16;
 if(!loaderRunning)return NO;
 if(op==0xfb01)return preflightVerified && !eraseConfirmed && !outData && n==16 && addr==activeSector && writableSector(addr);
 if(op==0xfb04)return preflightVerified && eraseConfirmed && outData && writableSector(activeSector) && addr==activePage && addr>=activeSector && addr<=activeSector+4096-256 && !(addr%256) && n==256 && len==256 && outData.length==256 && targetImage.length==IMAGE_SIZE && !memcmp(outData.bytes,(const uint8_t *)targetImage.bytes+addr,256) && ((unsigned)c[9]|(unsigned)c[10]<<8)==crc16(outData.bytes,n);
 if(outData)return NO;
 if(op==0xfc09)return addr==0xac6900 && n==16;
 if(op==0xfc0a || op==0xfc0b)return n==16;
 if(op==0xfd05)return flashSize && n>0 && n<=4096 && len==n && addr<flashSize && n<=flashSize-addr;
 if(op==0xfc0c)return verified && addr==1 && n==16;
 return NO;
}

static NSData *transfer(IOUSBHostPipe *out,IOUSBHostPipe *in,const uint8_t *c,int clen,NSUInteger n,NSData *outData){
 if(!allowed(c,clen,n,outData)){puts("HOST_ALLOWLIST_REFUSED");return nil;}
 uint16_t op=(uint16_t)c[0]<<8|c[1];
 uint32_t thisTag=++tag;commandCount++;
 NSMutableData *cbw=[NSMutableData dataWithLength:31];uint8_t *p=cbw.mutableBytes;
 memcpy(p,"USBC",4);le32(p+4,thisTag);le32(p+8,(uint32_t)n);p[12]=outData?0:0x80;p[14]=clen;memcpy(p+15,c,clen);
 NSError *e=nil;NSUInteger done=0;
 if(op==0xfb01)eraseAttempted++;
 if(op==0xfb04)programAttempted++;
 if(![out sendIORequestWithData:cbw bytesTransferred:&done completionTimeout:3 error:&e] || done!=31){err("CBW_FAILED",e);return nil;}
 NSMutableData *data=[NSMutableData dataWithLength:outData?0:n],*csw=[NSMutableData dataWithLength:13];NSUInteger received=0;
 if(outData){
  NSMutableData *sending=[outData mutableCopy];
  if(![out sendIORequestWithData:sending bytesTransferred:&done completionTimeout:10 error:&e] || done!=n){err("OUT_DATA_FAILED",e);return nil;}
 }else if(![in sendIORequestWithData:data bytesTransferred:&received completionTimeout:10 error:&e]){
  err("DATA_FAILED",e);if((uint32_t)e.code!=0xe0005000 && (uint32_t)e.code!=0xe000404f)return nil;
  e=nil;if(![in clearStallWithError:&e]){err("CLEAR_HALT_FAILED",e);return nil;}received=0;
 }
 if(received==13 && !memcmp(data.bytes,"USBS",4)){memcpy(csw.mutableBytes,data.bytes,13);done=13;received=0;}
 else if(![in sendIORequestWithData:csw bytesTransferred:&done completionTimeout:10 error:&e]){err("CSW_FAILED",e);return nil;}
 const uint8_t *s=csw.bytes;
 if(done!=13 || memcmp(s,"USBS",4) || rdLE(s+4)!=thisTag || s[12]!=0 || rdLE(s+8)!=0 || (!outData && received!=n)){
  printf("BAD_COMPLETION op=%02x%02x status=%u residue=%u received=%lu expected=%lu\n",c[0],c[1],s[12],rdLE(s+8),(unsigned long)received,(unsigned long)n);return nil;
 }
 if(op==0xfb06)uploaded+=(uint32_t)n;
 if(op==0xfb01)eraseCompleted++;
 if(op==0xfb04){programCompleted++;programBytes+=n;}
 return data;
}
static NSData *command(IOUSBHostPipe *out,IOUSBHostPipe *in,uint16_t op,uint32_t arg){
 uint8_t c[16];cdb16(c,op);if(op==0xfc09 || op==0xfc0c || op==0xfb01)be32(c+2,arg);
 NSData *d=transfer(out,in,c,16,16,nil);
 if(!d || ((const uint8_t *)d.bytes)[0]!=(op>>8) || ((const uint8_t *)d.bytes)[1]!=(op&255)){printf("COMMAND_RESPONSE_INVALID op=%04x\n",op);return nil;}return d;
}
static NSData *readFlash(IOUSBHostPipe *out,IOUSBHostPipe *in,uint32_t addr,unsigned len){uint8_t c[16];cdb16(c,0xfd05);be32(c+2,addr);c[6]=len>>8;c[7]=len;return transfer(out,in,c,16,len,nil);}
static BOOL saveImage(NSData *data,NSString *name){
 NSString *p=path(name);int fd=open(p.fileSystemRepresentation,O_CREAT|O_EXCL|O_WRONLY,0600);
 if(fd<0){perror("create image");return NO;}
 BOOL ok=write(fd,data.bytes,data.length)==(ssize_t)data.length && fsync(fd)==0 && fcntl(fd,F_FULLFSYNC)==0;
 fchown(fd,ownerUID,ownerGID);close(fd);
 if(!ok){perror("persist image");return NO;}
 NSData *disk=[NSData dataWithContentsOfFile:p];return disk && [disk isEqualToData:data];
}
static NSData *readWhole(IOUSBHostPipe *out,IOUSBHostPipe *in,const char *label,NSData *compare){
 NSMutableData *data=[NSMutableData dataWithCapacity:IMAGE_SIZE];
 for(uint32_t off=0;off<IMAGE_SIZE;off+=512){@autoreleasepool{
  NSData *d=readFlash(out,in,off,512);
  if(!d){printf("%s_READ_FAILED offset=0x%08x\n",label,off);saveImage(data,[NSString stringWithFormat:@"%s-failed.partial",label]);return nil;}
  [data appendData:d];
  if(compare && memcmp((const uint8_t *)compare.bytes+off,d.bytes,512)){
   printf("%s_BYTE_MISMATCH offset=0x%08x\n",label,off);saveImage(data,[NSString stringWithFormat:@"%s-mismatch.partial",label]);return nil;
  }
  if(!((off+512)%1048576))printf("%s_PROGRESS bytes=%u total=%u\n",label,off+512,IMAGE_SIZE);
 }}return data;
}
static BOOL journal(int fd,NSString *line){NSData *d=[[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];return write(fd,d.bytes,d.length)==(ssize_t)d.length && fsync(fd)==0;}
static BOOL writePage(IOUSBHostPipe *out,IOUSBHostPipe *in,uint32_t addr){
 const uint8_t *bytes=(const uint8_t *)targetImage.bytes+addr;uint8_t c[16];cdb16(c,0xfb04);be32(c+2,addr);c[6]=1;c[7]=0;c[8]=0;
 uint16_t crc=crc16(bytes,256);c[9]=crc&255;c[10]=crc>>8;
 return transfer(out,in,c,16,256,[NSData dataWithBytes:bytes length:256])!=nil;
}

static NSData *identity(IOUSBHostPipe *out,IOUSBHostPipe *in){
 uint8_t iq[6]={0x12,0,0,0,36,0},sense[6]={3,0,0,0,18,0};
 for(unsigned attempt=0;attempt<3;attempt++){
  NSData *d=transfer(out,in,iq,6,36,nil);if(d)return d;
  NSData *v=transfer(out,in,sense,6,18,nil);if(v){const uint8_t *p=v.bytes;printf("ROM_SENSE key=%u asc=%u ascq=%u\n",p[2]&15,p[12],p[13]);}
  usleep(250000);
 }return nil;
}
static int restore(IOUSBHostPipe *out,IOUSBHostPipe *in){
 NSData *idn=identity(out,in);
 if(!idn)return 10;const uint8_t *idb=idn.bytes;
 if(memcmp(idb+8,"BR35",4) || memcmp(idb+16,"UBOOT1.00",9)){puts("NOT_EXPECTED_BR35_ROM");return 11;}
 puts("CONFIRMED BR35 UBOOT1.00; starting fixed RAM payload upload.");
 for(unsigned offset=0;offset<sizeof(br35_payload);offset+=512){
  unsigned n=(unsigned)MIN(512,sizeof(br35_payload)-offset);uint8_t c[16];cdb16(c,0xfb06);be32(c+2,RAM_BASE+offset);c[6]=n>>8;c[7]=n;c[8]=0;
  uint16_t crc=crc16(br35_payload+offset,n);c[9]=crc&255;c[10]=crc>>8;
  if(!transfer(out,in,c,16,n,[NSData dataWithBytes:br35_payload+offset length:n]))return 12;
 }
 printf("RAM_UPLOAD_COMPLETE bytes=%u address=0x%08x\n",uploaded,RAM_BASE);
 // FD07 only on the fixed uploaded ordinary-RAM range, never MMIO.
 for(unsigned off=0;off<sizeof(br35_payload);off+=512){
  unsigned n=(unsigned)MIN(512,sizeof(br35_payload)-off);uint8_t c[16];cdb16(c,0xfd07);be32(c+2,RAM_BASE+off);c[6]=n>>8;c[7]=n;
  NSData *back=transfer(out,in,c,16,n,nil);
  if(!back || memcmp(back.bytes,br35_payload+off,n)){puts("RAM_LOADER_READBACK_MISMATCH_NO_EXECUTION");return 12;}
 }
 ramVerified=YES;manifest[@"ram_loader_readback_verified"]=@YES;saveManifest();
 uint8_t jump[16];cdb16(jump,0xfb08);be32(jump+2,RAM_BASE);jump[6]=0; jump[7]=0x81;
 NSData *jr=transfer(out,in,jump,16,16,nil);
 if(!jr || ((const uint8_t *)jr.bytes)[0]!=0xfb || ((const uint8_t *)jr.bytes)[1]!=8){puts("RAM_JUMP_NOT_CONFIRMED");return 13;}
 loaderRunning=YES;manifest[@"ram_loader_started"]=@YES;puts("RAM_LOADER_STARTED arg=0x0081");
 // Key query is unit-specific; retain locally without printing its bytes.
 NSData *key=command(out,in,0xfc09,0xac6900);
 if(!key){puts("READ_UNLOCK_QUERY_FAILED");return 14;}
 if(expectedKeyResponse.length!=16 || key.length!=16 || memcmp((const uint8_t *)key.bytes+6,(const uint8_t *)expectedKeyResponse.bytes+6,2)){
  puts("DEVICE_CHIPKEY_MISMATCH_NO_FLASH_WRITE");return 14;
 }
 manifest[@"device_key_matches_original_backup"]=@YES;
 [key writeToFile:path(@"chipkey-response.private.bin") atomically:YES];ownership(path(@"chipkey-response.private.bin"));
 NSData *online=command(out,in,0xfc0a,0),*prefix=command(out,in,0xfc0b,0);
 if(!online || !prefix)return 15;
 const uint8_t *on=online.bytes,*pr=prefix.bytes;uint32_t jedec=rdLE(on+4),prefixID=(uint32_t)pr[2]<<16|(uint32_t)pr[3]<<8|pr[4];unsigned density=jedec&255;
 printf("FLASH_ID type=0x%02x jedec=0x%08x prefix=0x%06x density=%u\n",on[2],jedec,prefixID,density);
 if(on[2]!=3 || jedec!=0x005e4018 || prefixID!=0x005e40 || density!=24){puts("EXACT_FLASH_GEOMETRY_MISMATCH");return 16;}
 flashSize=IMAGE_SIZE;
 manifest[@"flash_jedec_id"]=@"0x005e4018";manifest[@"flash_bytes"]=@(flashSize);manifest[@"read_chunk_bytes"]=@512;manifest[@"program_page_bytes"]=@256;saveManifest();
 NSData *before=readWhole(out,in,"PREBACKUP",nil);
 if(!before || !saveImage(before,@"before.bin")){puts("PREBACKUP_NOT_SAFELY_SAVED");return 17;}
 manifest[@"before_sha256"]=sha(before.bytes,before.length);saveManifest();
 if(!readWhole(out,in,"PREVERIFY",before))return 18;
 const uint8_t *old=before.bytes,*stock=originalImage.bytes;
 if(memcmp(old,bootReference.bytes,APP_START) || memcmp(old+KEY_START,stock+KEY_START,4096)){
  puts("BOOT_OR_KEY_REGION_DIFFERS_ABORT_NO_FLASH_WRITE");return 19;
 }
 if(![sha(old+0x3000,0x112000-0x3000) isEqual:@"d631fe47f98a4a7c2a71841174a43371d73f9428529e85201ec1c39115876304"]){puts("APPLICATION_TAIL_DIFFERS_NO_WRITE");return 19;}
 NSMutableData *expected=[before mutableCopy];
 memcpy((uint8_t*)expected.mutableBytes+APP_START,stock+APP_START,APP_END-APP_START);
 targetImage=[expected copy];expectedResultSHA=sha(targetImage.bytes,targetImage.length);
 const uint8_t *wanted=targetImage.bytes;
 if(memcmp(old,wanted,APP_START)||memcmp(old+APP_END,wanted+APP_END,IMAGE_SIZE-APP_END)){puts("PROTECTED_REGION_DIFFERS_NO_WRITE");return 20;}
 manifest[@"boot_sha256_before"]=sha(old,APP_START);
 manifest[@"only_allowed_erase_sector"]=@0x2000;

 if(!saveImage(targetImage,@"expected-after.bin"))return 20;
 manifest[@"expected_after_sha256"]=expectedResultSHA;
 manifest[@"button_recovery_and_current_data_preserved"]=@YES;
 NSMutableArray *sectors=[NSMutableArray array];unsigned differing=0,forced=0;
 for(uint32_t off=APP_START;off<APP_END;off+=4096){
  BOOL changed=memcmp(old+off,wanted+off,4096)!=0,application=off<APP_END;
  if(changed)differing++;if(application)forced++;
  if(changed || application)[sectors addObject:@(off)];
 }
 manifest[@"before_backup_twice_verified"]=@YES;manifest[@"boot_and_key_regions_match"]=@YES;
 manifest[@"planned_sector_addresses"]=sectors;manifest[@"planned_sector_count"]=@(sectors.count);manifest[@"forced_application_sectors"]=@(forced);manifest[@"differing_sectors"]=@(differing);
 manifest[@"phase"]=@"preflight-complete";saveManifest();
 if(forced!=1 || sectors.count!=1)return 20;
 [sectors removeObject:@(APP_START)];[sectors addObject:@(APP_START)]; // app metadata last
 int jfd=open(path(@"sector-journal.jsonl").fileSystemRepresentation,O_CREAT|O_EXCL|O_WRONLY,0600);if(jfd<0){perror("open journal");return 20;}fchown(jfd,ownerUID,ownerGID);
 preflightVerified=YES;unsigned restored=0;
 printf("PREFLIGHT_PASSED sectors=%lu forced_app=%u differing=%u; starting actual sector erase/program.\n",(unsigned long)sectors.count,forced,differing);
 @try {
  for(NSNumber *sector in sectors){@autoreleasepool{
   activeSector=sector.unsignedIntValue;activePage=UINT32_MAX;eraseConfirmed=NO;
   manifest[@"active_sector"]=@(activeSector);manifest[@"phase"]=@"erasing-sector";saveManifest();
   if(!journal(jfd,[NSString stringWithFormat:@"{\"stage\":\"before-erase\",\"offset\":%u}",activeSector]))return 22;
   if(!command(out,in,0xfb01,activeSector)){printf("ERASE_FAILED offset=0x%08x\n",activeSector);return 23;}
   // Read all 4 KiB to prove erase completed before any programming.
   for(unsigned off=0;off<4096;off+=512){NSData *d=readFlash(out,in,activeSector+off,512);if(!d || !allFF(d.bytes,d.length)){printf("ERASE_VERIFY_FAILED offset=0x%08x\n",activeSector+off);return 24;}}
   eraseConfirmed=YES;manifest[@"phase"]=@"programming-sector";
   for(unsigned off=0;off<4096;off+=256){activePage=activeSector+off;if(allFF(wanted+activePage,256))continue;if(!writePage(out,in,activePage)){printf("PROGRAM_FAILED offset=0x%08x\n",activePage);return 25;}}
   activePage=UINT32_MAX;
   for(unsigned off=0;off<4096;off+=512){NSData *d=readFlash(out,in,activeSector+off,512);if(!d || memcmp(d.bytes,wanted+activeSector+off,512)){printf("SECTOR_VERIFY_FAILED offset=0x%08x\n",activeSector+off);return 26;}}
   if(!journal(jfd,[NSString stringWithFormat:@"{\"stage\":\"sector-verified\",\"offset\":%u}",activeSector]))return 27;
   restored++;manifest[@"sectors_verified"]=@(restored);manifest[@"phase"]=@"sector-verified";saveManifest();
   if(restored==1 || !(restored%16) || restored==sectors.count)printf("RESTORE_PROGRESS sectors=%u total=%lu last=0x%08x programmed_bytes=%llu\n",restored,(unsigned long)sectors.count,activeSector,(unsigned long long)programBytes);
  }}
 } @finally{close(jfd);activeSector=UINT32_MAX;activePage=UINT32_MAX;eraseConfirmed=NO;}
 preflightVerified=NO;manifest[@"phase"]=@"full-readback";saveManifest();
 NSData *after=readWhole(out,in,"READBACK",targetImage);
 if(!after || ![sha(after.bytes,after.length) isEqual:expectedResultSHA] || !saveImage(after,@"after.bin"))return 28;
 if(eraseCompleted!=sectors.count || !programCompleted || restored!=sectors.count)return 29;
 if(memcmp(after.bytes,before.bytes,APP_START)||memcmp((const uint8_t*)after.bytes+APP_END,old+APP_END,IMAGE_SIZE-APP_END))return 31;
 manifest[@"boot_sha256_after"]=sha(after.bytes,APP_START);
 manifest[@"outside_test_sector_bytewise_preserved"]=@YES;
 verified=YES;manifest[@"after_sha256"]=sha(after.bytes,after.length);manifest[@"full_readback_matches_expected"]=@YES;manifest[@"restore_verified"]=@YES;manifest[@"complete"]=@YES;manifest[@"phase"]=@"restore-verified";saveManifest();
 printf("RESTORE_VERIFIED bytes=%u sha256=%s erase_count=%llu program_count=%llu\n",IMAGE_SIZE,expectedResultSHA.UTF8String,(unsigned long long)eraseCompleted,(unsigned long long)programCompleted);
 puts("REQUEST_NORMAL_REBOOT_AFTER_VERIFIED_RESTORE");NSData *reset=command(out,in,0xfc0c,1);manifest[@"reboot_response_received"]=@(reset!=nil);saveManifest();
 return 0;
}

static int inspect(io_service_t svc){
 NSError *e=nil;IOUSBHostDevice *dev=[[IOUSBHostDevice alloc] initWithIOService:svc options:IOUSBHostObjectInitOptionsDeviceCapture queue:nil error:&e interestHandler:nil];if(!dev){err("CAPTURE_FAILED",e);return 3;}
 IOUSBHostInterface *iface=nil;int result=4;
 @try {
  const IOUSBConfigurationDescriptor *cfg=dev.configurationDescriptor;
  if(!cfg){if(![dev configureWithValue:1 matchInterfaces:NO error:&e])return 4;cfg=dev.configurationDescriptor;}
  for(int attempt=0;attempt<6 && !iface;attempt++){
   io_iterator_t it=0;IORegistryEntryCreateIterator(dev.ioService,kIOServicePlane,kIORegistryIterateRecursively,&it);io_registry_entry_t x;
   while((x=IOIteratorNext(it))){if(IOObjectConformsTo(x,"IOUSBHostInterface") && prop(x,CFSTR("bInterfaceNumber"))==0 && prop(x,CFSTR("bInterfaceClass"))==8){iface=[[IOUSBHostInterface alloc] initWithIOService:x options:IOUSBHostObjectInitOptionsNone queue:nil error:&e interestHandler:nil];IOObjectRelease(x);break;}IOObjectRelease(x);}IOObjectRelease(it);if(!iface)usleep(100000);
  }
  if(!iface){err("INTERFACE_FAILED",e);return 5;}
  // Both endpoints were verified in the real E05 ROM-mode probe.
  IOUSBHostPipe *in=[iface copyPipeWithAddress:0x81 error:&e],*out=[iface copyPipeWithAddress:0x01 error:&e];if(!in || !out){err("PIPE_FAILED",e);return 6;}
  result=restore(out,in);
 } @catch(NSException *x){printf("EXCEPTION %s %s\n",x.name.UTF8String,x.reason.UTF8String);result=30;}
 @finally{if(iface)[iface destroy];[dev destroy];puts("CAPTURE_RELEASED_DRIVER_REMATCH_REQUESTED");}
 return result;
}
static BOOL loadTarget(void){
 targetImage=[NSData dataWithContentsOfFile:IMAGE_PATH];originalImage=targetImage;bootReference=[NSData dataWithContentsOfFile:BOOT_PATH];expectedKeyResponse=[NSData dataWithContentsOfFile:KEY_RESPONSE_PATH];
 if(bootReference.length!=IMAGE_SIZE || ![sha(bootReference.bytes,bootReference.length) isEqual:BOOT_SHA] || targetImage.length!=IMAGE_SIZE || ![sha(targetImage.bytes,targetImage.length) isEqual:IMAGE_SHA] || expectedKeyResponse.length!=16){puts("PINNED_ORIGINAL_IMAGE_OR_KEY_EVIDENCE_INVALID");return NO;}
 return YES;
}
static int selfCheck(void){
 unsigned checks=0;uint8_t c[16];
 #define CHECK(x) do{checks++;if(!(x)){printf("GUARD_SELF_CHECK_FAILED line=%d\n",__LINE__);return 2;}}while(0)
 CHECK(crc16((const uint8_t *)"123456789",9)==0x31c3);
 CHECK(crc16(br35_payload,512)==0x8848);
 CHECK(!writableSector(0));CHECK(!writableSector(0x1000));CHECK(!writableSector(KEY_START));CHECK(!writableSector(IMAGE_SIZE));CHECK(!writableSector(APP_START+1));
 CHECK(writableSector(APP_START));CHECK(!writableSector(KEY_START-4096));
 for(unsigned off=0;off<IMAGE_SIZE;off+=4096)CHECK(writableSector(off)==(off>=APP_START&&off<APP_END));
 cdb16(c,0xfb01);be32(c+2,APP_START);CHECK(!allowed(c,16,16,nil));
 loaderRunning=YES;flashSize=IMAGE_SIZE;activeSector=APP_START;CHECK(!allowed(c,16,16,nil));
 preflightVerified=YES;CHECK(allowed(c,16,16,nil));
 be32(c+2,APP_START+4096);CHECK(!allowed(c,16,16,nil));be32(c+2,APP_START);
 eraseConfirmed=YES;CHECK(!allowed(c,16,16,nil));
 activePage=APP_START;NSData *page=[NSData dataWithBytes:(const uint8_t *)targetImage.bytes+APP_START length:256];
 cdb16(c,0xfb04);be32(c+2,APP_START);c[6]=1;c[7]=0;c[8]=0;uint16_t crc=crc16(page.bytes,256);c[9]=crc;c[10]=crc>>8;
 CHECK(allowed(c,16,256,page));
 printf("FIRST_APP_PAGE_CDB=");for(int i=0;i<16;i++)printf("%02x",c[i]);puts("");
 NSMutableData *wrong=[page mutableCopy];((uint8_t *)wrong.mutableBytes)[0]^=1;CHECK(!allowed(c,16,256,wrong));
 CHECK(!allowed(c,16,512,page));activePage=APP_START+256;CHECK(!allowed(c,16,256,page));activePage=APP_START;
 c[9]^=1;CHECK(!allowed(c,16,256,page));c[9]^=1;
 eraseConfirmed=NO;CHECK(!allowed(c,16,256,page));eraseConfirmed=YES;
 preflightVerified=NO;CHECK(!allowed(c,16,256,page));preflightVerified=YES;
 uint16_t forbidden[]={0xfb00,0xfb02,0xfc0d,0xfc12,0xfb31,0xfd07};
 for(unsigned i=0;i<sizeof(forbidden)/sizeof(forbidden[0]);i++){cdb16(c,forbidden[i]);CHECK(!allowed(c,16,16,nil));CHECK(!allowed(c,16,256,page));}
 cdb16(c,0xfc0c);be32(c+2,1);CHECK(!allowed(c,16,16,nil));verified=YES;CHECK(allowed(c,16,16,nil));
 cdb16(c,0xfb08);be32(c+2,RAM_BASE);c[6]=0;c[7]=0x87;CHECK(!allowed(c,16,16,nil));
 loaderRunning=NO;uploaded=sizeof(br35_payload);CHECK(!allowed(c,16,16,nil));c[7]=0x81;CHECK(!allowed(c,16,16,nil));ramVerified=YES;CHECK(allowed(c,16,16,nil));
 cdb16(c,0xfd05);be32(c+2,IMAGE_SIZE-256);c[6]=2;c[7]=0;loaderRunning=YES;CHECK(!allowed(c,16,512,nil));
 loaderRunning=preflightVerified=eraseConfirmed=YES;
 for(unsigned a=0;a<IMAGE_SIZE;a+=256){
  activeSector=a&~4095u;activePage=a;NSData *p=[NSData dataWithBytes:(const uint8_t*)targetImage.bytes+a length:256];
  cdb16(c,0xfb04);be32(c+2,a);c[6]=1;c[7]=0;unsigned q=crc16(p.bytes,256);c[9]=q;c[10]=q>>8;
  CHECK(allowed(c,16,256,p)==(a>=0x2000&&a<0x3000));
 }
 loaderRunning=verified=preflightVerified=eraseConfirmed=ramVerified=NO;uploaded=flashSize=0;activePage=activeSector=UINT32_MAX;
 printf("SELF_CHECK_PASSED guard_cases=%u image_bytes=%u app_sectors=%u image_sha256=%s payload_sha256=%s\n",checks,IMAGE_SIZE,(APP_END-APP_START)/4096,IMAGE_SHA.UTF8String,PAYLOAD_SHA);
 return 0;
 #undef CHECK
}
int main(int argc,const char **argv){@autoreleasepool{
 setbuf(stdout,NULL);NSString *h=sha(br35_payload,sizeof(br35_payload));
 if(sizeof(br35_payload)!=27136 || strcmp(h.UTF8String,PAYLOAD_SHA)){puts("FIXED_PAYLOAD_HASH_FAILED");return 2;}
 if(!loadTarget())return 2;
 if(argc==2 && !strcmp(argv[1],"--self-check"))return selfCheck();
 if(argc!=2 || strcmp(argv[1],"--restore-single-app-sector") || geteuid()!=0){puts("Requires --restore-single-app-sector launched with sudo from Terminal. Restores only original app sectors; preserves verified button recovery and current user data; verifies all 16 MiB.");return 2;}
 const char *uid=getenv("SUDO_UID"),*gid=getenv("SUDO_GID");if(!uid || !gid || atoi(uid)<=0){puts("SUDO_USER_CONTEXT_REQUIRED");return 2;}ownerUID=(uid_t)atoi(uid);ownerGID=(gid_t)atoi(gid);umask(077);
 const char *parent="__E05_LAB_ROOT__/outputs/E05-R2-crash-test/restore-operations";mkdir(parent,0700);chown(parent,ownerUID,ownerGID);
 char tmpl[1024];snprintf(tmpl,sizeof(tmpl),"%s/restore-XXXXXX",parent);if(!mkdtemp(tmpl)){perror("mkdtemp");return 2;}chown(tmpl,ownerUID,ownerGID);outputDir=@(tmpl);
 manifest=[@{@"complete":@NO,@"device_family":@"BR35 / AC707N",@"rom_identity":@"4c4a:2942 / BR35 UBOOT1.00",@"usb_location":@"0x02100000",@"ram_payload_sha256":h,@"ram_address":@"0x102600",@"ram_argument":@"0x0081",@"target_image_sha256":IMAGE_SHA,@"target_image_path":IMAGE_PATH,@"chipkey_write_commands_sent":@0,@"whole_chip_erase_commands_sent":@0,@"boot_key_region_write_commands_sent":@0,@"phase":@"waiting-for-rom",@"started_at":[[NSDate date] description]} mutableCopy];saveManifest();
 printf("OUTPUT_DIR=%s\nREADY: write one application sector only (0x2000); preserve button-recovery boot and current data; two backups and full readback.\n",tmpl);
 time_t end=time(NULL)+180;
 while(time(NULL)<end){io_iterator_t it=0;IOServiceGetMatchingServices(kIOMainPortDefault,IOServiceMatching("IOUSBHostDevice"),&it);io_service_t s;
  while((s=IOIteratorNext(it))){if(prop(s,CFSTR("idVendor"))==0x4c4a && prop(s,CFSTR("idProduct"))==0x2942 && prop(s,CFSTR("locationID"))==USB_LOCATION){int r=inspect(s);IOObjectRelease(s);IOObjectRelease(it);manifest[@"exit_code"]=@(r);manifest[@"finished_at"]=[[NSDate date] description];saveManifest();printf("FINISHED result=%d complete=%s\n",r,verified?"yes":"no");return r;}IOObjectRelease(s);}IOObjectRelease(it);usleep(100000);
 }manifest[@"exit_code"]=@21;saveManifest();puts("TIMEOUT_NO_ROM");return 21;
}}
