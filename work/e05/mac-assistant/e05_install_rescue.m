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

// FIRST INSTALL ONLY: a separately signed helper with a fixed R2 boot image.
// Source boot must exactly match the verified factory boot or installed R2.
// Commit 0x1000 before 0; preserve actual OTP/config bytes, app, key and data.
// First installation is NOT power-loss atomic. No app updates in this helper.
static const uint32_t RAM_BASE=0x102600;
static uint64_t selectedRegistryID=0;
static NSData *factoryBoot;
static BOOL buildBootTarget(NSData *before);
static const char *PAYLOAD_SHA="2355764286e19e56439e1683fd147d61ec079e89d5af336a38cccd19a222442e";
static const uint32_t IMAGE_SIZE=0x1000000, APP_START=0x2000, KEY_START=0xfff000;
static NSString *resourceDirectory;
static uint32_t tag=0xe0520000,uploaded=0,flashSize=0;
static BOOL loaderRunning=NO,verified=NO,preflightVerified=NO,eraseConfirmed=NO,rootCommitAllowed=NO;
static uint32_t activeSector=UINT32_MAX, activePage=UINT32_MAX;
static uint64_t eraseAttempted=0,eraseCompleted=0,programAttempted=0,programCompleted=0,programBytes=0;
static NSData *targetImage, *bootReference;
static NSString *resource(NSString *name);
static BOOL embedded_chipkey_at(NSData *image,uint32_t offset,unsigned *key);
static NSString *expectedResultSHA;
static BOOL ramVerified=NO;
static NSString *bootReferencePath;
static NSString *const BOOT_SHA=@"45d11c7a105e1e617e066b83326d7a6894d6f0ca9c8969864d429c1a850fb05a";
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
static BOOL writableSector(uint32_t addr){return addr==0 || addr==4096;}
static BOOL commitPhaseAllows(uint32_t addr){return addr==(rootCommitAllowed?0u:4096u);}
static BOOL allFF(const void *bytes,NSUInteger n){const uint8_t *p=bytes;for(NSUInteger i=0;i<n;i++)if(p[i]!=255)return NO;return YES;}

static BOOL allowed(const uint8_t *c,int clen,NSUInteger n,NSData *outData){
 if(clen==6)return !outData && c[1]==0 && c[2]==0 && c[3]==0 && c[5]==0 && ((c[0]==0x12&&c[4]==36&&n==36)||(c[0]==3&&c[4]==18&&n==18));
 if(clen!=16)return NO;
 uint16_t op=((uint16_t)c[0]<<8)|c[1];uint32_t addr=rdBE(c+2);unsigned len=(unsigned)c[6]<<8|c[7];
 if(op==0xfb06)return !loaderRunning && outData && n>0 && n<=512 && n==len && addr==RAM_BASE+uploaded && uploaded+n<=sizeof(br35_payload) && !memcmp(outData.bytes,br35_payload+uploaded,n) && ((unsigned)c[9]|(unsigned)c[10]<<8)==crc16(outData.bytes,n);
 if(op==0xfd07)return !loaderRunning && !outData && n>0 && n<=512 && n==len && addr>=RAM_BASE && addr-RAM_BASE<=uploaded && n<=uploaded-(addr-RAM_BASE);
 if(op==0xfb08)return ramVerified && !loaderRunning && !outData && uploaded==sizeof(br35_payload) && addr==RAM_BASE && len==0x0081 && n==16;
 if(!loaderRunning)return NO;
 if(op==0xfb01)return preflightVerified && !eraseConfirmed && !outData && n==16 && addr==activeSector && writableSector(addr) && commitPhaseAllows(addr);
 if(op==0xfb04)return preflightVerified && eraseConfirmed && outData && writableSector(activeSector) && commitPhaseAllows(activeSector) && addr==activePage && addr>=activeSector && addr<=activeSector+4096-256 && !(addr%256) && n==256 && len==256 && outData.length==256 && targetImage.length==IMAGE_SIZE && !memcmp(outData.bytes,(const uint8_t *)targetImage.bytes+addr,256) && ((unsigned)c[9]|(unsigned)c[10]<<8)==crc16(outData.bytes,n);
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
 NSData *before=readWhole(out,in,"PREBACKUP",nil);
 if(!before || !saveImage(before,@"before.bin")){puts("PREBACKUP_NOT_SAFELY_SAVED");return 17;}
 manifest[@"before_sha256"]=sha(before.bytes,before.length);saveManifest();
 if(!readWhole(out,in,"PREVERIFY",before))return 18;
 manifest[@"before_backup_twice_verified"]=@YES;
 if(!buildBootTarget(before))return 19;
 const uint8_t *old=before.bytes,*wanted=targetImage.bytes;
 manifest[@"boot_source_class"]=[before isEqual:targetImage]?@"already-R2":@"verified-factory";
 manifest[@"boot_and_embedded_chipkey_match"]=@YES;
 manifest[@"key_region_preserved_byte_for_byte"]=@YES;
 manifest[@"expected_after_sha256"]=expectedResultSHA;
 manifest[@"source_boot_sha256"]=sha(old,APP_START);
 manifest[@"target_boot_sha256"]=BOOT_SHA;
 manifest[@"planned_sector_count"]=[before isEqual:targetImage]?@0:@2;
 manifest[@"phase"]=@"preflight-complete";saveManifest();
 if(!saveImage(targetImage,@"expected-after.bin"))return 20;
 if([before isEqual:targetImage]){
  verified=YES;manifest[@"complete"]=@YES;manifest[@"already_installed"]=@YES;
  manifest[@"no_flash_write_required"]=@YES;manifest[@"phase"]=@"already-installed";saveManifest();
  puts("R2_ALREADY_INSTALLED; no erase/program commands; requesting normal reboot");
  NSData *reset=command(out,in,0xfc0c,1);manifest[@"reboot_response_received"]=@(reset!=nil);saveManifest();return 0;
 }
 int jfd=open(path(@"sector-journal.jsonl").fileSystemRepresentation,O_CREAT|O_EXCL|O_WRONLY,0600);
 if(jfd<0){perror("open journal");return 20;}fchown(jfd,ownerUID,ownerGID);
 preflightVerified=YES;rootCommitAllowed=NO;
 puts("BOOT_PREFLIGHT_PASSED sectors=2; source=factory_or_R2; fixed R2; app/key/data preserved");
 @try{
  const uint32_t sectors[2]={4096,0};
  for(unsigned index=0;index<2;index++){
   activeSector=sectors[index];activePage=UINT32_MAX;eraseConfirmed=NO;
   manifest[@"active_sector"]=@(activeSector);manifest[@"phase"]=@"erasing-boot-sector";saveManifest();
   if(!journal(jfd,[NSString stringWithFormat:@"{\"stage\":\"before-erase\",\"offset\":%u}",activeSector]))return 22;
   printf("BOOT_SECTOR_COMMIT address=0x%04x; keep USB connected\n",activeSector);
   if(!command(out,in,0xfb01,activeSector))return 23;
   for(unsigned off=0;off<4096;off+=512){
    NSData *d=readFlash(out,in,activeSector+off,512);
    if(!d || !allFF(d.bytes,d.length))return 24;
   }
   eraseConfirmed=YES;manifest[@"phase"]=@"programming-boot-sector";saveManifest();
   for(unsigned page=1;page<=16;page++){
    activePage=activeSector+(page%16)*256;
    if(!writePage(out,in,activePage))return 25;
   }
   activePage=UINT32_MAX;
   for(unsigned off=0;off<4096;off+=512){
    NSData *d=readFlash(out,in,activeSector+off,512);
    if(!d || memcmp(d.bytes,wanted+activeSector+off,512))return 26;
   }
   if(!journal(jfd,[NSString stringWithFormat:@"{\"stage\":\"sector-verified\",\"offset\":%u}",activeSector]))return 27;
   manifest[@"sectors_verified"]=@(index+1);manifest[@"phase"]=@"boot-sector-verified";saveManifest();
   if(index==0){
    for(unsigned off=0;off<4096;off+=512){
     NSData *d=readFlash(out,in,off,512);
     if(!d || memcmp(d.bytes,old+off,512)){puts("ROOT_CHANGED_BEFORE_COMMIT");return 26;}
    }
    rootCommitAllowed=YES;
   }
   printf("BOOT_INSTALL_PROGRESS sectors=%u total=2\n",index+1);
  }
 }@finally{close(jfd);activeSector=activePage=UINT32_MAX;eraseConfirmed=preflightVerified=rootCommitAllowed=NO;}
 manifest[@"phase"]=@"full-readback";saveManifest();
 NSData *after=readWhole(out,in,"READBACK",targetImage);
 if(!after || ![sha(after.bytes,after.length) isEqual:expectedResultSHA] || !saveImage(after,@"after.bin"))return 28;
 unsigned expectedPages=APP_START/256;
 if(eraseCompleted!=2 || programCompleted!=expectedPages)return 29;
 if(memcmp(after.bytes,bootReference.bytes,APP_START) ||
    memcmp((const uint8_t*)after.bytes+APP_START,old+APP_START,IMAGE_SIZE-APP_START))return 31;
 verified=YES;manifest[@"after_sha256"]=sha(after.bytes,after.length);
 manifest[@"full_readback_matches_expected"]=@YES;manifest[@"flash_install_verified"]=@YES;
 manifest[@"application_and_data_unchanged"]=@YES;manifest[@"actual_otp_config_unchanged"]=@YES;
 manifest[@"complete"]=@YES;manifest[@"phase"]=@"boot-install-verified";saveManifest();
 puts("BOOT_INSTALL_VERIFIED; full 16 MiB readback; confirm normal UI and manual rescue separately");
 NSData *reset=command(out,in,0xfc0c,1);manifest[@"reboot_response_received"]=@(reset!=nil);saveManifest();return 0;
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
static NSString *resource(NSString *name){return [resourceDirectory stringByAppendingPathComponent:name];}
static BOOL loadResources(void){
 const char *dir=getenv("E05_RESOURCE_DIR");if(!dir){puts("RESOURCE_DIRECTORY_REQUIRED");return NO;}resourceDirectory=@(dir);
 bootReferencePath=resource(@"r2-boot-8k.bin");bootReference=[NSData dataWithContentsOfFile:bootReferencePath];
 if(bootReference.length!=APP_START || ![sha(bootReference.bytes,bootReference.length) isEqual:BOOT_SHA]){puts("BUNDLED_RESCUE_BOOT_INVALID");return NO;}
 return YES;
}
static BOOL anyNonFF(const uint8_t *bytes,size_t count){
 for(size_t i=0;i<count;i++)if(bytes[i]!=255)return YES;
 return NO;
}
static BOOL loadBootResources(void){
 if(!loadResources())return NO;
 factoryBoot=[NSData dataWithContentsOfFile:resource(@"factory-boot-8k.bin")];
 if(factoryBoot.length!=APP_START || ![sha(factoryBoot.bytes,factoryBoot.length) isEqual:@"6a363ae4b7011ce4601ea1b1650c739fa54a67f56d1b7c8e47fb252e10380ece"]){
  puts("FACTORY_BOOT_REFERENCE_INVALID");return NO;
 }
 if(memcmp((const uint8_t*)factoryBoot.bytes+0xf8c,(const uint8_t*)bootReference.bytes+0x1200,135) ||
    !allFF((const uint8_t*)factoryBoot.bytes+0x1200,256) ||
    memcmp((const uint8_t*)factoryBoot.bytes+0x1013,(const uint8_t*)bootReference.bytes+0x1013,0x1200-0x1013) ||
    memcmp((const uint8_t*)factoryBoot.bytes+0x1300,(const uint8_t*)bootReference.bytes+0x1300,APP_START-0x1300)){
  puts("FACTORY_CONFIG_COPY_OR_OTP_REFERENCE_INVALID");return NO;
 }
 return YES;
}
static BOOL buildBootTarget(NSData *before){
 if(before.length!=IMAGE_SIZE)return rejectPlan(@"FULL_16_MIB_BACKUP_REQUIRED");
 const uint8_t *old=(const uint8_t*)before.bytes;
 BOOL installed=!memcmp(old,bootReference.bytes,APP_START);
 BOOL factory=!memcmp(old,factoryBoot.bytes,APP_START);
 if(!installed && !factory)return rejectPlan(@"UNKNOWN_BOOT_VERSION_NO_BOOT_WRITE");
 unsigned sourceKey=0,targetKey=0;
 if(!embedded_chipkey_at(before,installed?0x1200:0xf8c,&sourceKey) ||
    !embedded_chipkey_at(bootReference,0x1200,&targetKey))
  return rejectPlan(@"EMBEDDED_CHIPKEY_CRC_INVALID_NO_BOOT_WRITE");
 if(sourceKey!=targetKey)return rejectPlan(@"EMBEDDED_CHIPKEY_MISMATCH_NO_BOOT_WRITE");
 NSMutableData *wanted=[before mutableCopy];memcpy(wanted.mutableBytes,bootReference.bytes,APP_START);
 if(!installed && anyNonFF(old+0x1287,0x1300-0x1287))return rejectPlan(@"R2_CONFIG_PAGE_NOT_RESERVED_NO_BOOT_WRITE");
 if(memcmp((const uint8_t*)wanted.bytes+APP_START,old+APP_START,IMAGE_SIZE-APP_START) ||
    memcmp((const uint8_t*)wanted.bytes+0x1013,old+0x1013,0x1200-0x1013) ||
    memcmp((const uint8_t*)wanted.bytes+0x1300,old+0x1300,APP_START-0x1300)){
  return rejectPlan(@"APPLICATION_DATA_OR_ACTUAL_OTP_CHANGED");
 }
 targetImage=[wanted copy];expectedResultSHA=sha(targetImage.bytes,targetImage.length);return YES;
}
static int selfCheckBoot(void){
 unsigned checks=0;uint8_t c[16];
 #define CHECK(x) do{checks++;if(!(x)){printf("BOOT_GUARD_FAILED line=%d\n",__LINE__);return 2;}}while(0)
 NSMutableData *sample=[NSMutableData dataWithLength:IMAGE_SIZE];
 uint8_t *b=sample.mutableBytes;
 for(unsigned i=APP_START;i<IMAGE_SIZE;i++)b[i]=(uint8_t)(i^(i>>8));
 memcpy(b,factoryBoot.bytes,APP_START);
 CHECK(buildBootTarget(sample));CHECK(!memcmp(targetImage.bytes,bootReference.bytes,APP_START));
 CHECK(!memcmp((const uint8_t*)targetImage.bytes+APP_START,b+APP_START,IMAGE_SIZE-APP_START));
 CHECK(!memcmp((const uint8_t*)targetImage.bytes+0x1013,b+0x1013,0x1200-0x1013));
 CHECK(!memcmp((const uint8_t*)targetImage.bytes+0x1300,b+0x1300,APP_START-0x1300));
 CHECK(buildBootTarget(targetImage));NSData *known=targetImage;
 NSMutableData *bad=[sample mutableCopy];((uint8_t*)bad.mutableBytes)[0]^=1;CHECK(!buildBootTarget(bad));
 bad=[sample mutableCopy];((uint8_t*)bad.mutableBytes)[0xf8c+33]^=1;CHECK(!buildBootTarget(bad));
 bad=[sample mutableCopy];((uint8_t*)bad.mutableBytes)[KEY_START]^=1;CHECK(buildBootTarget(bad));
 NSMutableData *dynamicKey=[sample mutableCopy];
 for(unsigned i=0;i<4096;i++)((uint8_t*)dynamicKey.mutableBytes)[KEY_START+i]=(uint8_t)(i*37u+19u);
 CHECK(buildBootTarget(dynamicKey));
 CHECK(!memcmp((const uint8_t*)targetImage.bytes+KEY_START,(const uint8_t*)dynamicKey.bytes+KEY_START,4096));
 CHECK(!buildBootTarget([sample subdataWithRange:NSMakeRange(0,APP_START)]));
 targetImage=known;
 CHECK(crc16((const uint8_t*)"123456789",9)==0x31c3);
 CHECK(writableSector(0));CHECK(writableSector(4096));CHECK(!writableSector(1));CHECK(!writableSector(APP_START));
 cdb16(c,0xfb01);be32(c+2,4096);activeSector=4096;
 CHECK(!allowed(c,16,16,nil));loaderRunning=YES;flashSize=IMAGE_SIZE;CHECK(!allowed(c,16,16,nil));
 preflightVerified=YES;CHECK(allowed(c,16,16,nil));
 be32(c+2,0);activeSector=0;CHECK(!allowed(c,16,16,nil));rootCommitAllowed=YES;CHECK(allowed(c,16,16,nil));
 rootCommitAllowed=NO;
 for(unsigned phase=0;phase<2;phase++){
  rootCommitAllowed=phase;eraseConfirmed=NO;activeSector=phase?0:4096;
  for(unsigned addr=0;addr<IMAGE_SIZE;addr+=4096){
   cdb16(c,0xfb01);be32(c+2,addr);CHECK(allowed(c,16,16,nil)==(addr==activeSector));
  }
  eraseConfirmed=YES;
  for(unsigned addr=0;addr<IMAGE_SIZE;addr+=256){
   activePage=addr;NSData *page=[known subdataWithRange:NSMakeRange(addr,256)];
   cdb16(c,0xfb04);be32(c+2,addr);c[6]=1;c[7]=0;
   uint16_t q=crc16(page.bytes,page.length);c[9]=q;c[10]=q>>8;
   CHECK(allowed(c,16,256,page)==(addr>=activeSector && addr<activeSector+4096));
   if(addr==activeSector){c[9]^=1;CHECK(!allowed(c,16,256,page));c[9]^=1;}
  }
 }
 cdb16(c,0xfc09);CHECK(!allowed(c,16,16,nil));be32(c+2,0xac6900);CHECK(allowed(c,16,16,nil));
 CHECK(!allowed(c,16,15,nil));CHECK(!allowed(c,16,16,known));
 uint16_t forbidden[]={0xfb00,0xfb02,0xfc0d,0xfc12,0xfb31};
 for(unsigned i=0;i<sizeof(forbidden)/sizeof(forbidden[0]);i++){cdb16(c,forbidden[i]);CHECK(!allowed(c,16,16,nil));}
 cdb16(c,0xfc0c);be32(c+2,1);CHECK(!allowed(c,16,16,nil));verified=YES;CHECK(allowed(c,16,16,nil));
 loaderRunning=verified=preflightVerified=eraseConfirmed=rootCommitAllowed=ramVerified=NO;
 activeSector=activePage=UINT32_MAX;flashSize=uploaded=0;
 printf("BOOT_SELF_CHECK_PASSED checks=%u; fixed_R2; factory_or_R2_only; commit_4096_then_0; key_region_bytewise_preserved\n",checks);
 return 0;
 #undef CHECK
}
int main(int argc,const char **argv){@autoreleasepool{
 setbuf(stdout,NULL);
 if(!loadBootResources())return 2;
 NSString *h=sha(br35_payload,sizeof(br35_payload));
 if(sizeof(br35_payload)!=27136 || strcmp(h.UTF8String,PAYLOAD_SHA)){puts("FIXED_PAYLOAD_HASH_FAILED");return 2;}
 if(argc==2 && !strcmp(argv[1],"--self-check"))return selfCheckBoot();
 if(argc==6 && !strcmp(argv[1],"--plan-install") && !strcmp(argv[5],"E05-PLAN-NO-USB")){
  NSData *image=offlineBackup(argv[2],argv[3]);
  if(!image || !buildBootTarget(image) || !saveOfflinePlan(argv[4]))return 2;
  printf("OFFLINE_BOOT_PLAN_PASSED already_installed=%s; no_USB_access; no_Flash_writes\n",[image isEqual:targetImage]?"yes":"no");return 0;
 }
 if(argc!=3 || strcmp(argv[1],"--install-r2-once") || strcmp(argv[2],"E05-INSTALL-R2-BOOT-8K")){puts("FIXED_FIRST_INSTALL_ACK_REQUIRED");return 2;}
 if(geteuid()!=0){puts("ROOT_REQUIRED");return 2;}
 const char *uid=getenv("SUDO_UID"),*gid=getenv("SUDO_GID"),*out=getenv("E05_OPERATION_DIR"),*registry=getenv("E05_USB_REGISTRY_ID");
 if(!uid || !gid || !out || !registry || atoi(uid)<=0){puts("USER_AND_OUTPUT_CONTEXT_REQUIRED");return 2;}
 char *endptr=NULL;selectedRegistryID=strtoull(registry,&endptr,10);
 if(!selectedRegistryID || !endptr || *endptr){puts("EXACT_DEVICE_SELECTION_REQUIRED");return 2;}
 int lockfd=open("/var/run/e05-r2-flash.lock",O_CREAT|O_NOFOLLOW|O_RDWR,0600);
 if(lockfd<0 || flock(lockfd,LOCK_EX|LOCK_NB)){puts("ANOTHER_OPERATION_IS_RUNNING");if(lockfd>=0)close(lockfd);return 32;}
 ownerUID=(uid_t)atoi(uid);ownerGID=(gid_t)atoi(gid);umask(077);outputDir=@(out);
 BOOL isDir=NO;if(![[NSFileManager defaultManager] fileExistsAtPath:outputDir isDirectory:&isDir] || !isDir){puts("OUTPUT_DIRECTORY_MISSING");return 2;}
 chown(outputDir.fileSystemRepresentation,ownerUID,ownerGID);chmod(outputDir.fileSystemRepresentation,0700);
 manifest=[@{@"operation":@"install-rescue",@"complete":@NO,@"first_install_power_loss_protected":@NO,
  @"usb_registry_id":@(selectedRegistryID),@"ram_payload_sha256":h,@"target_boot_sha256":BOOT_SHA,
  @"allowed_boot_erase_sectors":@[@4096,@0],@"application_write_commands_sent":@0,
  @"chipkey_write_commands_sent":@0,@"whole_chip_erase_commands_sent":@0,@"key_region_write_commands_sent":@0,
  @"normal_boot_verified":@NO,@"manual_rescue_verified":@NO,@"phase":@"waiting-for-rom",
  @"started_at":[[NSDate date] description]} mutableCopy];saveManifest();
 puts("READY: fixed R2 first install; full backup twice; boot sectors only; first-install power loss is NOT protected");
 time_t until=time(NULL)+180;
 while(time(NULL)<until){
  io_iterator_t it=0;IOServiceGetMatchingServices(kIOMainPortDefault,IOServiceMatching("IOUSBHostDevice"),&it);io_service_t s;
  while((s=IOIteratorNext(it))){
   uint64_t rid=0;IORegistryEntryGetRegistryEntryID(s,&rid);
   if(rid==selectedRegistryID && prop(s,CFSTR("idVendor"))==0x4c4a && prop(s,CFSTR("idProduct"))==0x2942){
    int r=inspect(s);IOObjectRelease(s);IOObjectRelease(it);
    manifest[@"exit_code"]=@(r);manifest[@"finished_at"]=[[NSDate date] description];saveManifest();
    printf("FINISHED result=%d complete=%s\n",r,verified?"yes":"no");return r;
   }IOObjectRelease(s);
  }IOObjectRelease(it);usleep(100000);
 }
 manifest[@"exit_code"]=@21;saveManifest();puts("TIMEOUT_NO_ROM");return 21;
}}
