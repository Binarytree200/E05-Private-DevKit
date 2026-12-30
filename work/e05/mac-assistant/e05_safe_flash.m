#import <Foundation/Foundation.h>
#import <IOUSBHost/IOUSBHost.h>
#include <IOKit/IOKitLib.h>
#include <CommonCrypto/CommonDigest.h>
#include <sys/stat.h>
#include <sys/file.h>
#include <fcntl.h>
#include <unistd.h>
#include <time.h>
#include "br35_payload.h"

// Update only the verified application payload. Keep R2 and all live data outside it.
static const uint32_t RAM_BASE=0x102600;
static uint64_t selectedRegistryID=0;
static const char *PAYLOAD_SHA="2355764286e19e56439e1683fd147d61ec079e89d5af336a38cccd19a222442e";
static const uint32_t IMAGE_SIZE=0x1000000, APP_START=0x2000, APP_END=0x112000, APP_HEADER_SIZE=0x10ff40, APP_DATA_SIZE=0x10fe40, KEY_START=0xfff000;
static const uint32_t APP_IMAGE_END=APP_START+APP_HEADER_SIZE;
static NSString *targetImagePath;
static NSString *resourceDirectory;
static NSString *targetImageSHA;
static uint32_t tag=0xe0520000,uploaded=0,flashSize=0;
static BOOL loaderRunning=NO,verified=NO,preflightVerified=NO,eraseConfirmed=NO;
static uint32_t activeSector=UINT32_MAX, activePage=UINT32_MAX;
static uint64_t eraseAttempted=0,eraseCompleted=0,programAttempted=0,programCompleted=0,programBytes=0;
static NSData *targetImage, *bootReference;
static NSString *resource(NSString *name);
static BOOL embedded_chipkey_at(NSData *image,uint32_t offset,unsigned *key);
static BOOL buildApplicationTarget(NSData *before);
static NSArray<NSNumber *> *applicationSectors(NSData *before);
static NSString *expectedResultSHA;
static BOOL ramVerified=NO;
static NSString *bootReferencePath;
static NSString *const BOOT_SHA=@"45d11c7a105e1e617e066b83326d7a6894d6f0ca9c8969864d429c1a850fb05a";
static uid_t ownerUID;static gid_t ownerGID;static BOOL verifyOnly=NO;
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
static void saveManifest(void){manifest[@"usb_command_count"]=@(commandCount);manifest[@"erase_commands_attempted"]=@(eraseAttempted);manifest[@"erase_commands_completed"]=@(eraseCompleted);manifest[@"flash_program_commands_attempted"]=@(programAttempted);manifest[@"flash_program_commands_completed"]=@(programCompleted);manifest[@"flash_program_bytes"]=@(programBytes);NSData *d=[NSJSONSerialization dataWithJSONObject:manifest options:NSJSONWritingPrettyPrinted error:NULL];[d writeToFile:path(@"manifest.json") atomically:YES];ownership(path(@"manifest.json"));}
static BOOL rejectPlan(NSString *reason){
 manifest[@"preflight_error"]=reason;manifest[@"phase"]=@"preflight-rejected";
 puts(reason.UTF8String);return NO;
}
static NSData *offlineBackup(const char *pathArg,const char *digestArg){
 NSData *image=[NSData dataWithContentsOfFile:@(pathArg)];
 if(image.length!=IMAGE_SIZE || ![sha(image.bytes,image.length) isEqual:@(digestArg)]){
  puts("BACKUP_HASH_OR_SIZE_INVALID");return nil;
 }
 return image;
}
static BOOL saveOfflinePlan(const char *destination){
 if(commandCount || eraseAttempted || programAttempted || preflightVerified || targetImage.length!=IMAGE_SIZE)return NO;
 int fd=open(destination,O_CREAT|O_EXCL|O_WRONLY,0600);
 if(fd<0){perror("create plan");return NO;}
 BOOL ok=write(fd,targetImage.bytes,targetImage.length)==(ssize_t)targetImage.length && fsync(fd)==0;
 close(fd);
 if(!ok){unlink(destination);return NO;}
 printf("usb_commands=%llu erase_attempted=%llu program_attempted=%llu\n",
        (unsigned long long)commandCount,(unsigned long long)eraseAttempted,(unsigned long long)programAttempted);
 return YES;
}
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
 NSData *response=command(out,in,0xfc09,0xac6900);
 if(!response){puts("READ_UNLOCK_QUERY_FAILED");return 14;}
 if(response.length!=16 || ![sha((const uint8_t*)response.bytes+6,2) isEqual:@"e2106e27da4f2cb7bcb6acf172572acc7e096224866dac006c6e1a87a1609d50"]){
  rejectPlan(@"DEVICE_CHIPKEY_MISMATCH_NO_FLASH_WRITE");return 14;
 }
 manifest[@"device_response_matches_reference"]=@YES;
 manifest[@"chipkey_source"]=@"verified-boot-descriptor";
 NSData *online=command(out,in,0xfc0a,0),*prefix=command(out,in,0xfc0b,0);
 if(!online || !prefix)return 15;
 const uint8_t *on=online.bytes,*pr=prefix.bytes;uint32_t jedec=rdLE(on+4),prefixID=(uint32_t)pr[2]<<16|(uint32_t)pr[3]<<8|pr[4];unsigned density=jedec&255;
 printf("FLASH_ID type=0x%02x jedec=0x%08x prefix=0x%06x density=%u\n",on[2],jedec,prefixID,density);
 if(on[2]!=3 || jedec!=0x005e4018 || prefixID!=0x005e40 || density!=24){puts("EXACT_FLASH_GEOMETRY_MISMATCH");return 16;}
 flashSize=IMAGE_SIZE;
 manifest[@"flash_jedec_id"]=@"0x005e4018";manifest[@"flash_bytes"]=@(flashSize);manifest[@"read_chunk_bytes"]=@512;manifest[@"program_page_bytes"]=@256;saveManifest();
 if(verifyOnly){
  NSMutableData *boot=[NSMutableData dataWithCapacity:APP_START];
  for(unsigned off=0;off<APP_START;off+=512){NSData *d=readFlash(out,in,off,512);if(!d)return 17;[boot appendData:d];}
  if(memcmp(boot.bytes,bootReference.bytes,APP_START)){puts("RESCUE_BOOT_MISMATCH");return 18;}
  if(!saveImage(boot,@"rescue-boot-readback.bin"))return 19;
  unsigned key=0;if(!embedded_chipkey_at(boot,0x1200,&key))return 20;
  verified=YES;manifest[@"rescue_boot_verified"]=@YES;manifest[@"flash_writes"]=@0;manifest[@"complete"]=@YES;manifest[@"phase"]=@"rescue-verified";saveManifest();
  puts("RESCUE_VERIFIED; Flash writes=0; requesting normal reboot");
  NSData *reset=command(out,in,0xfc0c,1);manifest[@"reboot_response_received"]=@(reset!=nil);saveManifest();return 0;
 }
 NSData *before=readWhole(out,in,"PREBACKUP",nil);
 if(!before || !saveImage(before,@"before.bin")){puts("PREBACKUP_NOT_SAFELY_SAVED");return 17;}
 manifest[@"before_sha256"]=sha(before.bytes,before.length);saveManifest();
 if(!readWhole(out,in,"PREVERIFY",before))return 18;
 manifest[@"before_backup_twice_verified"]=@YES;
 if(!buildApplicationTarget(before))return 19;
 const uint8_t *old=before.bytes,*wanted=targetImage.bytes;
 manifest[@"allowed_erase_range"]=@"0x2000..0x111fff";
 manifest[@"application_payload_end_exclusive"]=@(APP_IMAGE_END);
 if(!saveImage(targetImage,@"expected-after.bin"))return 20;
 manifest[@"expected_after_sha256"]=expectedResultSHA;
 manifest[@"button_recovery_and_current_data_preserved"]=@YES;
 NSArray<NSNumber *> *sectors=applicationSectors(before);unsigned differing=(unsigned)sectors.count;
 manifest[@"key_region_preserved_byte_for_byte"]=@YES;
 manifest[@"planned_sector_addresses"]=sectors;manifest[@"planned_sector_count"]=@(sectors.count);manifest[@"differing_sectors"]=@(differing);
 manifest[@"phase"]=@"preflight-complete";saveManifest();
 if(differing==0){
  verified=YES;manifest[@"no_flash_write_required"]=@YES;manifest[@"complete"]=@YES;manifest[@"phase"]=@"already-current";saveManifest();
  puts("APPLICATION_ALREADY_MATCHES_SELECTED_IMAGE");NSData *reset=command(out,in,0xfc0c,1);manifest[@"reboot_response_received"]=@(reset!=nil);saveManifest();return 0;
 }
 int jfd=open(path(@"sector-journal.jsonl").fileSystemRepresentation,O_CREAT|O_EXCL|O_WRONLY,0600);if(jfd<0){perror("open journal");return 20;}fchown(jfd,ownerUID,ownerGID);
 preflightVerified=YES;unsigned restored=0;
 printf("PREFLIGHT_PASSED sectors=%lu differing=%u; starting protected application write.\n",(unsigned long)sectors.count,differing);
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
 if(memcmp(after.bytes,before.bytes,APP_START)||memcmp((const uint8_t*)after.bytes+APP_IMAGE_END,old+APP_IMAGE_END,IMAGE_SIZE-APP_IMAGE_END))return 31;
 manifest[@"boot_sha256_after"]=sha(after.bytes,APP_START);
 manifest[@"outside_application_region_bytewise_preserved"]=@YES;
 verified=YES;manifest[@"after_sha256"]=sha(after.bytes,after.length);manifest[@"full_readback_matches_expected"]=@YES;manifest[@"application_flash_verified"]=@YES;manifest[@"complete"]=@YES;manifest[@"phase"]=@"restore-verified";saveManifest();
 printf("RESTORE_VERIFIED bytes=%u sha256=%s erase_count=%llu program_count=%llu\n",IMAGE_SIZE,expectedResultSHA.UTF8String,(unsigned long long)eraseCompleted,(unsigned long long)programCompleted);
 puts("REQUEST_NORMAL_REBOOT_AFTER_VERIFIED_APPLICATION_WRITE");NSData *reset=command(out,in,0xfc0c,1);manifest[@"reboot_response_received"]=@(reset!=nil);saveManifest();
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
static uint16_t rd16le(const uint8_t *p){return (uint16_t)p[0]|(uint16_t)p[1]<<8;}
static unsigned decode_embedded_chipkey(const uint8_t *data){
 unsigned sum=0;for(unsigned i=0;i<16;i++)sum+=data[i];sum&=255;
 if(sum>=0xe0)sum=0xaa;else if(sum<=0x10)sum=0x55;
 unsigned key=0;for(unsigned i=0;i<16;i++)if((unsigned)(data[16+i]^data[15-i])<sum)key|=1u<<i;
 return key;
}
static BOOL embedded_chipkey_at(NSData *image,uint32_t offset,unsigned *key){
 if(!image || image.length<APP_START || offset>APP_START-34){puts("EMBEDDED_CHIPKEY_REGION_INVALID");return NO;}
 const uint8_t *blob=(const uint8_t*)image.bytes+offset;
 if(crc16(blob,32)!=rd16le(blob+32)){puts("EMBEDDED_CHIPKEY_CRC_INVALID");return NO;}
 *key=decode_embedded_chipkey(blob);return YES;
}
static BOOL validate_app_crc(NSData *image,unsigned key){
 NSMutableData *plain=[image mutableCopy];uint8_t *p=plain.mutableBytes;
 for(uint32_t off=APP_START;off<APP_END;off+=32){
  unsigned k=key^((off-APP_START)>>2);
  for(uint32_t pos=off;pos<MIN(off+32u,APP_END);pos++){
   p[pos]^=k&255;k=(((k<<1)^((k&0x8000)?0x1021:0))&65535);
  }
 }
 const uint8_t *a=p+APP_START;
 if(crc16(a+2,30)!=rd16le(a) || crc16(a+34,30)!=rd16le(a+32)){puts("APP_HEADER_CRC_INVALID");return NO;}
 if(rdLE(a+4)!=0xc000100 || rdLE(a+8)!=APP_HEADER_SIZE || a[12]!=0x83){puts("APP_PARENT_LAYOUT_INVALID");return NO;}
 const uint8_t *c=a+32;
 if(rdLE(c+4)!=256 || rdLE(c+8)!=APP_DATA_SIZE || c[12]!=0x82){puts("APP_CHILD_LAYOUT_INVALID");return NO;}
 if(crc16(p+APP_START+256,APP_DATA_SIZE)!=rd16le(a+34)){puts("APP_DATA_CRC_INVALID");return NO;}
 if(crc16(a+32,APP_HEADER_SIZE-32)!=rd16le(a+2)){puts("APP_PARENT_CRC_INVALID");return NO;}
 return YES;
}
static NSString *resource(NSString *name){return [resourceDirectory stringByAppendingPathComponent:name];}
static BOOL loadResources(void){
 const char *dir=getenv("E05_RESOURCE_DIR");if(!dir){puts("RESOURCE_DIRECTORY_REQUIRED");return NO;}resourceDirectory=@(dir);
 bootReferencePath=resource(@"r2-boot-8k.bin");bootReference=[NSData dataWithContentsOfFile:bootReferencePath];
 if(bootReference.length!=APP_START || ![sha(bootReference.bytes,bootReference.length) isEqual:BOOT_SHA]){puts("BUNDLED_RESCUE_BOOT_INVALID");return NO;}
 return YES;
}
static BOOL loadTarget(void){
 if(verifyOnly)return YES;
 targetImage=[NSData dataWithContentsOfFile:targetImagePath];
 if(targetImage.length!=IMAGE_SIZE || ![sha(targetImage.bytes,targetImage.length) isEqual:targetImageSHA] || memcmp(targetImage.bytes,bootReference.bytes,APP_START)){puts("SELECTED_IMAGE_RESCUE_BOOT_MISMATCH");return NO;}
 unsigned key=0;if(!embedded_chipkey_at(targetImage,0x1200,&key))return NO;
 if(!validate_app_crc(targetImage,key))return NO;
 return YES;
}
static BOOL buildApplicationTarget(NSData *before){
 if(before.length!=IMAGE_SIZE || targetImage.length!=IMAGE_SIZE)return rejectPlan(@"FULL_16_MIB_BACKUP_REQUIRED");
 const uint8_t *old=(const uint8_t*)before.bytes,*candidate=(const uint8_t*)targetImage.bytes;
 if(memcmp(old,bootReference.bytes,APP_START))return rejectPlan(@"RESCUE_BOOT_MISMATCH_NO_WRITE");
 unsigned liveKey=0,candidateKey=0;
 if(!embedded_chipkey_at(before,0x1200,&liveKey) || !embedded_chipkey_at(targetImage,0x1200,&candidateKey) ||
    liveKey!=candidateKey)return rejectPlan(@"LIVE_AND_CANDIDATE_CHIPKEY_MISMATCH");
 NSMutableData *expected=[before mutableCopy];
 memcpy((uint8_t*)expected.mutableBytes+APP_START,candidate+APP_START,APP_IMAGE_END-APP_START);
 targetImage=[expected copy];expectedResultSHA=sha(targetImage.bytes,targetImage.length);
 const uint8_t *wanted=(const uint8_t*)targetImage.bytes;
 if(memcmp(old,wanted,APP_START)||memcmp(old+APP_IMAGE_END,wanted+APP_IMAGE_END,IMAGE_SIZE-APP_IMAGE_END))
  return rejectPlan(@"PROTECTED_REGION_DIFFERS_NO_WRITE");
 manifest[@"boot_sha256_before"]=sha(old,APP_START);
 manifest[@"boot_and_embedded_chipkey_match"]=@YES;
 manifest[@"outside_application_region_preserved"]=@YES;
 return YES;
}
static NSArray<NSNumber *> *applicationSectors(NSData *before){
 const uint8_t *old=before.bytes,*wanted=targetImage.bytes;
 NSMutableArray *sectors=[NSMutableArray array];
 for(uint32_t off=APP_START+4096;off<APP_END;off+=4096){
  if(memcmp(old+off,wanted+off,4096))[sectors addObject:@(off)];
 }
 // Commit the application header last, and only if it changed.
 if(memcmp(old+APP_START,wanted+APP_START,4096))[sectors addObject:@(APP_START)];
 return [sectors copy];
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
  CHECK(allowed(c,16,256,p)==(a>=APP_START&&a<APP_END));
 }
 loaderRunning=verified=preflightVerified=eraseConfirmed=ramVerified=NO;uploaded=flashSize=0;activePage=activeSector=UINT32_MAX;
 printf("SELF_CHECK_PASSED guard_cases=%u image_bytes=%u app_sectors=%u payload_sha256=%s\n",checks,IMAGE_SIZE,(APP_END-APP_START)/4096,PAYLOAD_SHA);
 return 0;
 #undef CHECK
}
static void prepare_selfcheck_target(void){
 NSMutableData *d=[NSMutableData dataWithLength:IMAGE_SIZE];memcpy(d.mutableBytes,bootReference.bytes,APP_START);targetImage=d;
}
int main(int argc,const char **argv){@autoreleasepool{
 setbuf(stdout,NULL);
 if(!loadResources())return 2;
 NSString *payloadHash=sha(br35_payload,sizeof(br35_payload));
 if(sizeof(br35_payload)!=27136 || strcmp(payloadHash.UTF8String,PAYLOAD_SHA)){puts("FIXED_PAYLOAD_HASH_FAILED");return 2;}
 if(argc==2 && !strcmp(argv[1],"--self-check")){prepare_selfcheck_target();return selfCheck();}
 if(argc==8 && !strcmp(argv[1],"--plan-application") && !strcmp(argv[7],"E05-PLAN-NO-USB")){
  NSData *before=offlineBackup(argv[2],argv[3]);if(!before)return 2;
  targetImagePath=@(argv[4]);targetImageSHA=@(argv[5]);
  if(!loadTarget() || !buildApplicationTarget(before))return 2;
  NSArray<NSNumber *> *sectors=applicationSectors(before);
  if(!saveOfflinePlan(argv[6]))return 2;
  printf("OFFLINE_APPLICATION_PLAN_PASSED sectors=%lu last=0x%x no_USB_access; no_Flash_writes\n",
         (unsigned long)sectors.count,sectors.lastObject.unsignedIntValue);
  return 0;
 }
 BOOL validateOnly=NO;
 if(argc==2 && !strcmp(argv[1],"--verify-rescue")){verifyOnly=YES;}
 else if(argc==5 && (!strcmp(argv[1],"--flash-image") || !strcmp(argv[1],"--validate-image"))){validateOnly=!strcmp(argv[1],"--validate-image");targetImagePath=@(argv[2]);targetImageSHA=@(argv[3]);if(strcmp(argv[4],"E05-R2-APP-ONLY")){puts("EXPLICIT_APP_ONLY_ACK_REQUIRED");return 2;}}
 else {puts("Usage: e05-safe-flash --verify-rescue | --flash-image/--validate-image IMAGE SHA256 E05-R2-APP-ONLY");return 2;}
 if(!loadTarget())return 2;
 if(validateOnly){puts("IMAGE_PREFLIGHT_PASSED; no USB access; no Flash writes");return 0;}
 if(geteuid()!=0){puts("ROOT_REQUIRED");return 2;}
 const char *uid=getenv("SUDO_UID"),*gid=getenv("SUDO_GID"),*out=getenv("E05_OPERATION_DIR"),*registry=getenv("E05_USB_REGISTRY_ID");
 if(!uid || !gid || !out || !registry || atoi(uid)<=0){puts("USER_AND_OUTPUT_CONTEXT_REQUIRED");return 2;}
 char *endptr=NULL;selectedRegistryID=strtoull(registry,&endptr,10);
 if(!selectedRegistryID || !endptr || *endptr){puts("EXACT_DEVICE_SELECTION_REQUIRED");return 2;}
 int lockfd=open("/var/run/e05-r2-flash.lock",O_CREAT|O_NOFOLLOW|O_RDWR,0600);
 if(lockfd<0 || flock(lockfd,LOCK_EX|LOCK_NB)){puts("ANOTHER_OPERATION_IS_RUNNING");if(lockfd>=0)close(lockfd);return 32;}
 ownerUID=(uid_t)atoi(uid);ownerGID=(gid_t)atoi(gid);umask(077);
 outputDir=@(out);BOOL isDir=NO;if(![[NSFileManager defaultManager] fileExistsAtPath:outputDir isDirectory:&isDir] || !isDir){puts("OUTPUT_DIRECTORY_MISSING");return 2;}
 chown(outputDir.fileSystemRepresentation,ownerUID,ownerGID);chmod(outputDir.fileSystemRepresentation,0700);
 manifest=[@{@"complete":@NO,@"device_family":@"BR35 / AC707N",@"rom_identity":@"4c4a:2942 / BR35 UBOOT1.00",@"usb_registry_id":@(selectedRegistryID),@"ram_payload_sha256":payloadHash,@"ram_address":@"0x102600",@"ram_argument":@"0x0081",@"chipkey_write_commands_sent":@0,@"whole_chip_erase_commands_sent":@0,@"boot_key_region_write_commands_sent":@0,@"verify_only":@(verifyOnly),@"phase":@"waiting-for-rom",@"started_at":[[NSDate date] description]} mutableCopy];
 if(!verifyOnly){manifest[@"target_image_sha256"]=targetImageSHA;manifest[@"target_image_path"]=targetImagePath;}
 saveManifest();printf("OUTPUT_DIR=%s\nREADY: %s; protected R2 boot; two full reads; no boot/key writes; full readback.\n",out,verifyOnly?"verify R2 rescue only":"write application region only");
 time_t end=time(NULL)+180;
 while(time(NULL)<end){io_iterator_t it=0;IOServiceGetMatchingServices(kIOMainPortDefault,IOServiceMatching("IOUSBHostDevice"),&it);io_service_t s;
  while((s=IOIteratorNext(it))){uint64_t rid=0;IORegistryEntryGetRegistryEntryID(s,&rid);if(prop(s,CFSTR("idVendor"))==0x4c4a && prop(s,CFSTR("idProduct"))==0x2942 && rid==selectedRegistryID){manifest[@"usb_location_id"]=@(prop(s,CFSTR("locationID")));int r=inspect(s);IOObjectRelease(s);IOObjectRelease(it);manifest[@"exit_code"]=@(r);manifest[@"finished_at"]=[[NSDate date] description];saveManifest();printf("FINISHED result=%d complete=%s\n",r,verified?"yes":"no");return r;}IOObjectRelease(s);}IOObjectRelease(it);usleep(100000);
 }manifest[@"exit_code"]=@21;saveManifest();puts("TIMEOUT_NO_ROM");return 21;
}}
