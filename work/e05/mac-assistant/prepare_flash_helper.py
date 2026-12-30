#!/usr/bin/env python3
"""Generate the relocatable, app-only E05 flash helper from the audited source."""

from pathlib import Path

WORK = Path(__file__).resolve().parent
ROOT = WORK.parents[2]
SRC = ROOT / "outputs/E05-R2-crash-test/e05_restore.m"
DST = WORK / "e05_safe_flash.m"


def replace(text: str, old: str, new: str) -> str:
    count = text.count(old)
    if count == 0:
        raise ValueError(f"{SRC}: missing source fragment: {old[:120]}")
    if count != 1:
        raise ValueError(f"{SRC}: ambiguous source fragment ({count}): {old[:120]}")
    return text.replace(old, new)


source = SRC.read_text()
source = replace(
    source,
    "// Install or restore one pinned application sector. Preserve installed button recovery,\n"
    "// current resources/user data, OTP config and unit key. No boot erase permitted.",
    "// Update only the verified application payload. Keep R2 and all live data outside it.",
)

source = replace(
    source,
    "static const uint32_t IMAGE_SIZE=0x1000000, APP_START=0x2000, APP_END=0x3000, KEY_START=0xfff000;",
    "static const uint32_t IMAGE_SIZE=0x1000000, APP_START=0x2000, APP_END=0x112000, APP_HEADER_SIZE=0x10ff40, APP_DATA_SIZE=0x10fe40, KEY_START=0xfff000;\n"
    "static const uint32_t APP_IMAGE_END=APP_START+APP_HEADER_SIZE;",
)
source = replace(
    source,
    'static NSString *const IMAGE_PATH=@"__E05_LAB_ROOT__/outputs/E05-R2-crash-test/restore-current-app.reference.bin";',
    "static NSString *targetImagePath;",
)
source = replace(
    source,
    'static NSString *const KEY_RESPONSE_PATH=@"__E05_LAB_ROOT__/outputs/E05-firmware-backup/factory-sample/chipkey-response.private.bin";',
    "static NSString *resourceDirectory;",
)
source = replace(
    source,
    'static NSString *const IMAGE_SHA=@"6c642f166532ed2d54646e5ac906b7a5a893212df8a979523ad2e6a705bb4e2f";',
    "static NSString *targetImageSHA;",
)
source = replace(
    source,
    'static NSString *const BOOT_PATH=@"__E05_LAB_ROOT__/outputs/E05-manual-recovery-R2/manual-recovery-r2-candidate.bin";',
    "static NSString *bootReferencePath;",
)
source = replace(
    source,
    'static NSString *const BOOT_SHA=@"faba767553677a7d8c788873c3eed3e3b78adab2574a996bc6902a01aa1732ea";',
    'static NSString *const BOOT_SHA=@"45d11c7a105e1e617e066b83326d7a6894d6f0ca9c8969864d429c1a850fb05a";',
)
source = replace(
    source,
    "static NSData *targetImage, *expectedKeyResponse, *originalImage, *bootReference;",
    "static NSData *targetImage, *bootReference;\n"
    "static NSString *resource(NSString *name);\n"
    "static BOOL embedded_chipkey_at(NSData *image,uint32_t offset,unsigned *key);\n"
    "static BOOL buildApplicationTarget(NSData *before);\n"
    "static NSArray<NSNumber *> *applicationSectors(NSData *before);",
)
source = replace(
    source,
    "static uid_t ownerUID;static gid_t ownerGID;",
    "static uid_t ownerUID;static gid_t ownerGID;static BOOL verifyOnly=NO;",
)
source = replace(
    source,
    "static const uint32_t RAM_BASE=0x102600, USB_LOCATION=0x02100000;",
    "static const uint32_t RAM_BASE=0x102600;\nstatic uint64_t selectedRegistryID=0;",
)
source = replace(source, "#include <sys/stat.h>", "#include <sys/stat.h>\n#include <sys/file.h>")

# Both helpers plan changes against a fresh full image. The offline entry points
# share their live planners, but never run the USB transport or enable writes.
source = replace(source, "static void cdb16(", r'''static BOOL rejectPlan(NSString *reason){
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
static void cdb16(''')
source = replace(source, 'error:nil];[d writeToFile:path(@"manifest.json")',
                 'error:NULL];[d writeToFile:path(@"manifest.json")')

# Validate that the selected image carries the fixed R2 boot and a valid embedded
# product chipkey descriptor. The live 4 KiB key region is runtime state and must
# never be compared to an older capture.
old_load = """static BOOL loadTarget(void){
 targetImage=[NSData dataWithContentsOfFile:IMAGE_PATH];originalImage=targetImage;bootReference=[NSData dataWithContentsOfFile:BOOT_PATH];expectedKeyResponse=[NSData dataWithContentsOfFile:KEY_RESPONSE_PATH];
 if(bootReference.length!=IMAGE_SIZE || ![sha(bootReference.bytes,bootReference.length) isEqual:BOOT_SHA] || targetImage.length!=IMAGE_SIZE || ![sha(targetImage.bytes,targetImage.length) isEqual:IMAGE_SHA] || expectedKeyResponse.length!=16){puts("PINNED_ORIGINAL_IMAGE_OR_KEY_EVIDENCE_INVALID");return NO;}
 return YES;
}"""

# Add structural app validation before any live Flash write. This checks the
# encrypted E05 application headers and CRC chain using the embedded product key.
validator = r"""static uint16_t rd16le(const uint8_t *p){return (uint16_t)p[0]|(uint16_t)p[1]<<8;}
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
"""
source = replace(source, old_load, validator)


# Keep the same compatibility check as 1.2.4, including the tested query order.
# Pin only the fingerprint of the two fields checked by the old helper. Neither
# the original private response nor the current one is copied into the bundle/log.
source = replace(
    source,
    """ // Key query is unit-specific; retain locally without printing its bytes.
 NSData *key=command(out,in,0xfc09,0xac6900);
 if(!key){puts("READ_UNLOCK_QUERY_FAILED");return 14;}
 if(expectedKeyResponse.length!=16 || key.length!=16 || memcmp((const uint8_t *)key.bytes+6,(const uint8_t *)expectedKeyResponse.bytes+6,2)){
  puts("DEVICE_CHIPKEY_MISMATCH_NO_FLASH_WRITE");return 14;
 }
 manifest[@"device_key_matches_original_backup"]=@YES;
 [key writeToFile:path(@"chipkey-response.private.bin") atomically:YES];ownership(path(@"chipkey-response.private.bin"));
""",
    """ NSData *response=command(out,in,0xfc09,0xac6900);
 if(!response){puts("READ_UNLOCK_QUERY_FAILED");return 14;}
 if(response.length!=16 || ![sha((const uint8_t*)response.bytes+6,2) isEqual:@"e2106e27da4f2cb7bcb6acf172572acc7e096224866dac006c6e1a87a1609d50"]){
  rejectPlan(@"DEVICE_CHIPKEY_MISMATCH_NO_FLASH_WRITE");return 14;
 }
 manifest[@"device_response_matches_reference"]=@YES;
 manifest[@"chipkey_source"]=@"verified-boot-descriptor";
""",
)


# Replace the one-sector application restore logic with a generic app-region
# updater. Other bytes always come from two fresh device reads.
new_live = """ manifest[@"before_backup_twice_verified"]=@YES;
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
 printf("PREFLIGHT_PASSED sectors=%lu differing=%u; starting protected application write.\\n",(unsigned long)sectors.count,differing);
"""
live_start = source.index(" const uint8_t *old=before.bytes")
live_end = source.index(" @try {", live_start)
source = source[:live_start] + new_live + source[live_end:]

# Verification-only branch directly after Flash geometry is established.
needle = """ flashSize=IMAGE_SIZE;
 manifest[@"flash_jedec_id"]=@"0x005e4018";manifest[@"flash_bytes"]=@(flashSize);manifest[@"read_chunk_bytes"]=@512;manifest[@"program_page_bytes"]=@256;saveManifest();"""
verify_branch = needle + """
 if(verifyOnly){
  NSMutableData *boot=[NSMutableData dataWithCapacity:APP_START];
  for(unsigned off=0;off<APP_START;off+=512){NSData *d=readFlash(out,in,off,512);if(!d)return 17;[boot appendData:d];}
  if(memcmp(boot.bytes,bootReference.bytes,APP_START)){puts("RESCUE_BOOT_MISMATCH");return 18;}
  if(!saveImage(boot,@"rescue-boot-readback.bin"))return 19;
  unsigned key=0;if(!embedded_chipkey_at(boot,0x1200,&key))return 20;
  verified=YES;manifest[@"rescue_boot_verified"]=@YES;manifest[@"flash_writes"]=@0;manifest[@"complete"]=@YES;manifest[@"phase"]=@"rescue-verified";saveManifest();
  puts("RESCUE_VERIFIED; Flash writes=0; requesting normal reboot");
  NSData *reset=command(out,in,0xfc0c,1);manifest[@"reboot_response_received"]=@(reset!=nil);saveManifest();return 0;
 }"""
source = replace(source, needle, verify_branch)

# Adjust manifest labels and final status for application updates.
source = replace(source, "after.bytes+APP_END,old+APP_END,IMAGE_SIZE-APP_END",
                 "after.bytes+APP_IMAGE_END,old+APP_IMAGE_END,IMAGE_SIZE-APP_IMAGE_END")
source = source.replace(
    'manifest[@"outside_test_sector_bytewise_preserved"]=@YES;',
    'manifest[@"outside_application_region_bytewise_preserved"]=@YES;',
)
source = source.replace(
    "CHECK(allowed(c,16,256,p)==(a>=0x2000&&a<0x3000));",
    "CHECK(allowed(c,16,256,p)==(a>=APP_START&&a<APP_END));",
)
source = source.replace(
    'manifest[@"restore_verified"]=@YES;',
    'manifest[@"application_flash_verified"]=@YES;',
)
source = source.replace(
    'puts("REQUEST_NORMAL_REBOOT_AFTER_VERIFIED_RESTORE");',
    'puts("REQUEST_NORMAL_REBOOT_AFTER_VERIFIED_APPLICATION_WRITE");',
)

# Replace main with a relocatable CLI and keep the self-check independent of a
# selected image. Runtime requires root and user identity from the GUI launcher.
start = source.index("int main(int argc,const char **argv)")
main_source = r"""static void prepare_selfcheck_target(void){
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
"""
source = source[:start] + main_source
source = source.replace(
    'printf("SELF_CHECK_PASSED guard_cases=%u image_bytes=%u app_sectors=%u image_sha256=%s payload_sha256=%s\\n",checks,IMAGE_SIZE,(APP_END-APP_START)/4096,IMAGE_SHA.UTF8String,PAYLOAD_SHA);',
    'printf("SELF_CHECK_PASSED guard_cases=%u image_bytes=%u app_sectors=%u payload_sha256=%s\\n",checks,IMAGE_SIZE,(APP_END-APP_START)/4096,PAYLOAD_SHA);',
)

DST.write_text(source)
print(DST)
