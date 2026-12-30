#!/usr/bin/env python3
"""Build a separate, fixed-image first-install helper. App flasher stays unchanged."""
from pathlib import Path

WORK = Path(__file__).resolve().parent
source = (WORK / "e05_safe_flash.m").read_text()


def replace(old: str, new: str) -> None:
    global source
    if source.count(old) != 1:
        raise RuntimeError(f"source fragment count {source.count(old)}: {old[:100]}")
    source = source.replace(old, new)


replace(
    "// Update only the verified application payload. Keep R2 and all live data outside it.",
    "// FIRST INSTALL ONLY: a separately signed helper with a fixed R2 boot image.\n"
    "// Source boot must exactly match the verified factory boot or installed R2.\n"
    "// Commit 0x1000 before 0; preserve actual OTP/config bytes, app, key and data.\n"
    "// First installation is NOT power-loss atomic. No app updates in this helper.",
)
replace(
    "static uint64_t selectedRegistryID=0;",
    "static uint64_t selectedRegistryID=0;\nstatic NSData *factoryBoot;\n"
    "static BOOL buildBootTarget(NSData *before);",
)
replace(
    "static BOOL loaderRunning=NO,verified=NO,preflightVerified=NO,eraseConfirmed=NO;",
    "static BOOL loaderRunning=NO,verified=NO,preflightVerified=NO,eraseConfirmed=NO,rootCommitAllowed=NO;",
)
replace(
    "static BOOL writableSector(uint32_t addr){return addr>=APP_START && addr<APP_END && !(addr%4096);}",
    "static BOOL writableSector(uint32_t addr){return addr==0 || addr==4096;}\n"
    "static BOOL commitPhaseAllows(uint32_t addr){return addr==(rootCommitAllowed?0u:4096u);}",
)
replace(
    "addr==activeSector && writableSector(addr);",
    "addr==activeSector && writableSector(addr) && commitPhaseAllows(addr);",
)
replace(
    "writableSector(activeSector) && addr==activePage",
    "writableSector(activeSector) && commitPhaseAllows(activeSector) && addr==activePage",
)
for app_only in (
    " APP_END=0x112000, APP_HEADER_SIZE=0x10ff40, APP_DATA_SIZE=0x10fe40,",
    "static const uint32_t APP_IMAGE_END=APP_START+APP_HEADER_SIZE;\n",
    "static NSString *targetImagePath;\n", "static NSString *targetImageSHA;\n",
    "static BOOL verifyOnly=NO;", "static BOOL buildApplicationTarget(NSData *before);\n",
    "static NSArray<NSNumber *> *applicationSectors(NSData *before);\n",
):
    replace(app_only, "")

live_start = source.index(" if(verifyOnly){", source.index("static int restore("))
live_end = source.index("static int inspect(io_service_t svc)", live_start)
source = source[:live_start] + r''' NSData *before=readWhole(out,in,"PREBACKUP",nil);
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

''' + source[live_end:]

start = source.index("static BOOL validate_app_crc(")
load_start = source.index("static NSString *resource(NSString *name){", start)
load_end = source.index("static BOOL loadTarget(void){", load_start)
source = source[:start] + source[load_start:load_end] + r'''static BOOL anyNonFF(const uint8_t *bytes,size_t count){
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
'''

if "UNIT_KEY_REGION_MISMATCH" in source or "keyReference" in source or "device_response_matches_reference" not in source:
    raise RuntimeError("unexpected first-install compatibility check")

(WORK / "e05_install_rescue.m").write_text(source)
print(WORK / "e05_install_rescue.m")
