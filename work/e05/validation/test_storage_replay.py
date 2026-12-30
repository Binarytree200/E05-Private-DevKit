#!/usr/bin/env python3
"""Exercise the E05 storage transaction code against RAM, without linking USB.

This optional lab test uses a saved factory image and matching saved compatibility
response. The response is an input only. Never include either in a distribution.
"""
from __future__ import annotations

import hashlib
import json
import os
import subprocess
import tempfile
from pathlib import Path

WORK = Path(__file__).resolve().parents[1] / "mac-assistant"
BOOT = WORK / "e05_install_rescue.m"
APP = WORK / "e05_safe_flash.m"

# Only the storage backing, status responses and fault injection are synthetic.
# The production command allowlist, two reads, backup, planner, journal, write
# loop, final readback, and decision to request a reboot all run unchanged.
STORAGE = r"""
static NSMutableData *simulatedDisk;
static NSData *recordedResponse;
static NSString *fault;
static unsigned readCount, rebootRequests;
static NSData *transfer(NSObject *out,NSObject *in,const uint8_t *c,int clen,NSUInteger n,NSData *outData){
 if(out || in || !allowed(c,clen,n,outData))abort();
 uint16_t op=(uint16_t)c[0]<<8|c[1];
 uint32_t addr=rdBE(c+2);
 uint8_t *disk=simulatedDisk.mutableBytes;
 NSMutableData *reply=[NSMutableData dataWithLength:n];
 uint8_t *r=reply.mutableBytes;
 memcpy(r,c,2);
 switch(op){
 case 0xfc09:
  if([fault isEqual:@"response"]){
   NSMutableData *bad=[recordedResponse mutableCopy];((uint8_t *)bad.mutableBytes)[6]^=1;
   return bad;
  }
  return recordedResponse;
 case 0xfc0a:
  r[2]=3;le32(r+4,[fault isEqual:@"geometry"]?0:0x005e4018);break;
 case 0xfc0b:
  r[2]=0;r[3]=0x5e;r[4]=0x40;break;
 case 0xfd05:
  if(addr+n>simulatedDisk.length || n!=512)abort();
  memcpy(r,disk+addr,n);
  if([fault isEqual:@"second-read"] && readCount==65535)r[n-1]^=1;
  if([fault isEqual:@"root-change"] && eraseCompleted==1 && programCompleted==16 && addr==0)r[0]^=1;
  if([fault isEqual:@"readback"] && addr+n==IMAGE_SIZE && eraseCompleted)r[n-1]^=1;
  readCount++;
  break;
 case 0xfb01:
  if(readCount<65536 || addr+4096>simulatedDisk.length || addr%4096)abort();
  if(![manifest[@"before_backup_twice_verified"] boolValue])abort();
  if(![[NSFileManager defaultManager] fileExistsAtPath:path(@"before.bin")] ||
     ![[NSFileManager defaultManager] fileExistsAtPath:path(@"expected-after.bin")])abort();
  eraseAttempted++;memset(disk+addr,255,4096);eraseCompleted++;
  if([fault isEqual:@"erase-check"])disk[addr]=0;
  break;
 case 0xfb04:
  if(n!=256 || addr+n>simulatedDisk.length || !allFF(disk+addr,n))abort();
  programAttempted++;
  if([fault isEqual:@"interrupted"] && programAttempted==2)return nil;
  memcpy(disk+addr,outData.bytes,n);programBytes+=n;programCompleted++;
  break;
 case 0xfc0c:
  rebootRequests++;
  if(!verified)abort();
  break;
 default: abort();
 }
 return reply;
}
"""

DRIVER = r"""
int main(int argc,const char **argv){@autoreleasepool{
 if(argc!=8 || geteuid()==0)return 90;
 ownerUID=getuid();ownerGID=getgid();umask(077);
 simulatedDisk=[NSMutableData dataWithContentsOfFile:@(argv[1])];
 recordedResponse=[NSData dataWithContentsOfFile:@(argv[2])];
 if(simulatedDisk.length!=IMAGE_SIZE || recordedResponse.length!=16)return 91;
 outputDir=@(argv[3]);fault=@(argv[4]);
 manifest=[@{@"complete":@NO,@"phase":@"fixture"} mutableCopy];
 #if FIRST_INSTALL
 if(!loadBootResources())return 92;
 #else
 verifyOnly=!strcmp(argv[7],"verify");
 targetImagePath=@(argv[5]);targetImageSHA=@(argv[6]);
 if(!loadResources() || !loadTarget())return 93;
 #endif
 loaderRunning=YES;
 int result=storageStage(nil,nil);
 manifest[@"simulated_reboot_requests"]=@(rebootRequests);
 manifest[@"simulated_storage_sha256"]=sha(simulatedDisk.bytes,simulatedDisk.length);
 manifest[@"simulated_read_count"]=@(readCount);
 saveManifest();
 return result;
}}
"""


def compile_replay(source: Path, target: Path) -> None:
    text = source.read_text()

    def part(start: str, end: str) -> str:
        if text.count(start) != 1 or text.count(end) != 1:
            raise RuntimeError(f"Review changed helper boundaries: {start}, {end}")
        return text[text.index(start):text.index(end)]

    code = "\n".join((
        "#import <Foundation/Foundation.h>",
        part("#include <CommonCrypto", "static int64_t prop("),
        part("static NSString *path(", "static NSData *transfer("),
        STORAGE,
        part("static NSData *command(", "static NSData *identity("),
        "static int storageStage(NSObject *out,NSObject *in){",
        part(" NSData *response=command(", "static int inspect("),
        part("static uint16_t rd16le(", "static int selfCheck"),
        DRIVER,
    )).replace("IOUSBHostPipe", "NSObject")
    if any(name in code for name in ("IOUSB", "IOKit", "IOService", "sendIORequest", "inspect(")):
        raise RuntimeError("Live transport in offline fixture")
    fixture = target.with_suffix(".m")
    fixture.write_text(code)
    subprocess.run(["clang", "-fobjc-arc", "-O1", "-framework", "Foundation",
                    "-I", WORK, f"-DFIRST_INSTALL={int(source == BOOT)}", fixture, "-o", target], check=True)
    links = subprocess.check_output(["otool", "-L", target], text=True)
    assert "IOUSBHost" not in links and "IOKit.framework" not in links


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def main() -> None:
    if not __debug__ or os.geteuid() == 0:
        raise SystemExit("Run as a regular user with Python assertions enabled.")
    before = Path(os.environ["E05_TEST_CAPTURE"]).read_bytes()
    response = Path(os.environ["E05_TEST_RESPONSE"]).resolve()
    lab = Path(os.environ["E05_LAB_ROOT"]).resolve() / "outputs"
    candidate = lab / "E05-R2-crash-test/restore-current-app.reference.bin"
    oem = lab / "E05-OEM-Voice/E05-OEM-App-R2.bin"
    boot = (WORK / "resources/r2-boot-8k.bin").read_bytes()
    assert len(before) == 0x1000000 and before[:8192] == (WORK / "resources/factory-boot-8k.bin").read_bytes()
    assert before[-4096:] != candidate.read_bytes()[-4096:]
    installed = boot + before[8192:]
    updated = installed[:8192] + candidate.read_bytes()[8192:0x111F40] + installed[0x111F40:]
    assert installed != updated
    results = []
    with tempfile.TemporaryDirectory(prefix="E05-replay-") as temp:
        root = Path(temp)
        for source in (BOOT, APP):
            compile_replay(source, root / source.stem)

        def check(name, helper, current, result, *, fault="none", expected=None, image=candidate,
                  verify=False, erased=(), token=None):
            with tempfile.TemporaryDirectory(dir=root) as case:
                directory = Path(case)
                snapshot = directory / "live.bin"
                snapshot.write_bytes(current)
                p = subprocess.run([root / helper.stem, snapshot, response, directory, fault,
                                    image, digest(image.read_bytes()), "verify" if verify else "run"],
                                   env={"E05_RESOURCE_DIR": str(WORK / "resources"), "HOME": case},
                                   text=True, capture_output=True)
                assert p.returncode == result, (name, p.returncode, p.stdout[-512:], p.stderr)
                m = json.loads((directory / "manifest.json").read_text())
                assert m["usb_command_count"] == 0
                assert m["complete"] is (result == 0), name
                assert m["simulated_reboot_requests"] == int(result == 0), name
                assert m["erase_commands_attempted"] == len(erased), name
                assert not list(directory.glob("*.private*"))
                if token:
                    assert token in p.stdout, (name, p.stdout[-256:])
                if not erased:
                    assert m["flash_program_commands_attempted"] == 0
                    assert m["simulated_storage_sha256"] == digest(current)
                if result in (0, 18, 19, 24, 25, 26, 28) and not verify:
                    assert (directory / "before.bin").read_bytes() == current
                    assert m["before_sha256"] == digest(current)
                if erased:
                    journal = (directory / "sector-journal.jsonl").read_text().splitlines()
                    records = list(map(json.loads, journal))
                    assert [v["offset"] for v in records if v["stage"] == "before-erase"] == list(erased)
                    assert m["before_backup_twice_verified"] is True
                if expected is not None:
                    assert m["simulated_storage_sha256"] == digest(expected), name
                    assert (directory / "after.bin").read_bytes() == expected
                    assert (directory / "expected-after.bin").read_bytes() == expected
                    assert m["full_readback_matches_expected"] is True
                    if helper == BOOT:
                        assert m["flash_program_commands_completed"] == 32
                if verify and result == 0:
                    assert (directory / "rescue-boot-readback.bin").read_bytes() == boot
                    assert m["simulated_read_count"] == 16
                if result != 0:
                    assert not (directory / "after.bin").exists()
                results.append(name)
                print("PASS", name, flush=True)

        check("install-factory", BOOT, before, 0, expected=installed, erased=(4096, 0))
        check("already-R2", BOOT, installed, 0, token="R2_ALREADY_INSTALLED")
        check("wrong-device-response", BOOT, before, 14, fault="response", token="DEVICE_CHIPKEY_MISMATCH")
        check("wrong-flash", BOOT, before, 16, fault="geometry", token="EXACT_FLASH_GEOMETRY_MISMATCH")
        check("unknown-boot", BOOT, bytes([before[0] ^ 1]) + before[1:], 19, token="UNKNOWN_BOOT_VERSION")
        check("inconsistent-backup", BOOT, before, 18, fault="second-read", token="PREVERIFY_BYTE_MISMATCH")
        check("incomplete-erase", BOOT, before, 24, fault="erase-check", erased=(4096,))
        check("interrupted-first-sector", BOOT, before, 25, fault="interrupted", erased=(4096,))
        check("unexpected-root-change", BOOT, before, 26, fault="root-change", erased=(4096,),
              token="ROOT_CHANGED_BEFORE_COMMIT")
        check("readback-tail-mismatch", BOOT, before, 28, fault="readback", erased=(4096, 0),
              token="READBACK_BYTE_MISMATCH")
        check("verify-rescue", APP, installed, 0, verify=True, token="RESCUE_VERIFIED")
        check("verify-factory", APP, before, 18, verify=True, token="RESCUE_BOOT_MISMATCH")
        check("reject-update-without-R2", APP, before, 19, token="RESCUE_BOOT_MISMATCH_NO_WRITE")
        check("application-no-op", APP, installed, 0, image=oem, token="APPLICATION_ALREADY_MATCHES")
        check("application-update", APP, installed, 0, expected=updated, erased=(0xc6000, 8192))
        check("application-restore", APP, updated, 0, expected=installed, image=oem, erased=(0xc6000, 8192))
        check("application-unstable-backup", APP, installed, 18, fault="second-read", token="PREVERIFY_BYTE_MISMATCH")
        check("application-write-interrupted", APP, installed, 25, fault="interrupted", erased=(0xc6000,))
        check("application-final-mismatch", APP, installed, 28, fault="readback", erased=(0xc6000, 8192),
              token="READBACK_BYTE_MISMATCH")
        if full := os.environ.get("E05_TEST_FULL_APP"):
            image = Path(full).resolve()
            # A full application replacement must commit the header last.
            full_order = (*range(0x3000, 0x112000, 4096), 0x2000)
            assert len(full_order) == 272
            live = bytearray(installed)
            live[0x111f40:0x112000] = bytes(range(192))
            live = bytes(live)
            replacement = live[:8192] + image.read_bytes()[8192:0x111f40] + live[0x111f40:]
            check("full-app-replacement", APP, live, 0, expected=replacement, image=image, erased=full_order)
            check("full-app-restore", APP, replacement, 0, expected=live, image=oem, erased=full_order)
    print(f"STORAGE_REPLAY_PASSED cases={len(results)}; Foundation-only; no USB or physical Flash")


if __name__ == "__main__":
    main()
