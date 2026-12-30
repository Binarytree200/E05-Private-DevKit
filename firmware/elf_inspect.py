#!/usr/bin/env python3
"""Extract ELF32 build sections without executing the SDK download scripts."""
import argparse,hashlib,json,struct
from pathlib import Path
ORDER=['.text','.data','.data_code','.overlay_aec','.overlay_aac','.ps_ram_data_code','.dcache_ram_data','.icache_ram_data_code']
def parse(path):
 b=path.read_bytes();assert b[:7]==b'\x7fELF\x01\x01\x01'
 h=struct.unpack_from('<HHIIIIIHHHHHH',b,16)
 assert h[10]==40
 raw=[struct.unpack_from('<10I',b,h[5]+i*40) for i in range(h[11])]
 strings=raw[h[12]];names=b[strings[4]:strings[4]+strings[5]]
 sections={}
 for s in raw:
  name=names[s[0]:].split(b'\0')[0].decode()
  sections[name]={'type':s[1],'flags':s[2],'address':s[3],'offset':s[4],'size':s[5]}
 return b,h,sections
def main():
 p=argparse.ArgumentParser();p.add_argument('elf',type=Path);p.add_argument('out',type=Path);a=p.parse_args()
 b,h,sections=parse(a.elf);a.out.mkdir(exist_ok=True,parents=True);image=bytearray();layout=[]
 for name in ORDER:
  s=sections.get(name)
  if s is None:continue
  assert s['type']!=8 or s['size']==0
  data=b[s['offset']:s['offset']+s['size']];assert len(data)==s['size']
  layout.append({'section':name,'runtime_address':hex(s['address']),'image_offset':hex(len(image)),'bytes':len(data)})
  (a.out/(name[1:]+'.section')).write_bytes(data);image.extend(data)
 if not 0 < len(image) <= 1113664:
  raise SystemExit(f'Application outside E05 payload range: {len(image)} bytes')
 (a.out/'application.raw.bin').write_bytes(image)
 result={'elf_sha256':hashlib.sha256(b).hexdigest(),'elf_bytes':len(b),'entry':hex(h[3]),'app_bytes':len(image),'app_sha256':hashlib.sha256(image).hexdigest(),'original_application_bytes':1113664,'within_original_application_size':len(image)<=1113664,'sections':layout,'hardware_tested':False,'flash_ready':False,'board_validation_pending':['cell compatibility, current, voltage, thermal behavior and termination', 'continuous operation and reboot cause', 'button and BLE on this build', 'touch and audio drivers', 'SDK runtime storage behavior']}
 (a.out/'build-result.json').write_text(json.dumps(result,ensure_ascii=False,indent=2)+'\n');print(json.dumps(result,ensure_ascii=False,indent=2))
if __name__=='__main__':main()
