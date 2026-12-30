#!/usr/bin/env python3
import hashlib,json,struct,sys
from pathlib import Path
from elf_inspect import parse
from verify_charge import verify_charge
root=Path(__file__).resolve().parent
b,h,sections=parse(Path(sys.argv[1]))
# Never silently omit allocatable orphan sections while building the application.
allowed={'.irq_stack','.mmu_tlb','.dcache_ram_bss','.text','.data','.data_code','.overlay_aec','.overlay_aac','.ps_ram_data_code','.dcache_ram_data','.icache_ram_data_code','.boot_info'}
orphans=[k for k,s in sections.items() if s['flags']&2 and s['type']!=8 and s['size'] and k not in allowed]
assert not orphans,orphans
# SDK download.c deliberately excludes these runtime work areas, despite this
# linker emitting them as PROGBITS. Only accept the known all-zero definitions.
for name in ['.boot_info','.irq_stack','.mmu_tlb','.dcache_ram_bss']:
    section=sections[name]
    assert not any(b[section['offset']:section['offset']+section['size']]),name
assert sections['.mmu_tlb']['address']<=0x101000

assert h[3]==0xc000100,hex(h[3])
text=sections['.text'];code=b[text['offset']:text['offset']+text['size']]
checks={}
for name in ['lcd-init','lcd-param','lcd-pins']:
 data=bytes.fromhex((root/'evidence'/f'{name}.hex').read_text())
 assert data in code, name+' is not in loadable .text'
 checks[name]={'bytes':len(data),'occurrences_in_text':code.count(data),'sha256':hashlib.sha256(data).hexdigest()}
# Verify the actual board platform object, not just an unused recovered table.
symsec=sections['.symtab']; strsec=sections['.strtab']
strings=b[strsec['offset']:strsec['offset']+strsec['size']]; symbols={}
for off in range(symsec['offset'],symsec['offset']+symsec['size'],16):
    name,value,size,info,other,index=struct.unpack_from('<IIIBBH',b,off)
    name=strings[name:strings.find(b'\0',name)].decode('utf-8','replace')
    symbols[name]=(value,size)
charging = verify_charge(code, text['address'], symbols)
assert 'lcd_spi_data' in symbols
addr,size=symbols['lcd_spi_data'];assert size==20
assert code[addr-text['address']:addr-text['address']+size]==bytes.fromhex((root/'evidence/lcd-pins.hex').read_text())
# Find the linked GATT table from the known prefix and check every attribute.
prefix=bytes.fromhex('0a0002000100002800180d000200020003280a0300002a')
a=code.find(prefix);assert a>=0;at=a;attrs={};previous=0
while True:
 size=int.from_bytes(code[at:at+2],'little')
 if not size:break
 assert size>=8 and at+size<=len(code)
 entry=code[at:at+size];handle=int.from_bytes(entry[4:6],'little');assert handle>previous
 attrs[handle]=entry;previous=handle;at+=size
uuid=lambda x:bytes.fromhex('6adf23c2f9be0080001066e9')+bytes([x])+bytes.fromhex('fde6c2')
assert attrs[0x16][8:]==uuid(0)
for handle,x in [(0x18,1),(0x1b,2),(0x1d,3),(0x20,5)]:assert attrs[handle][6:22]==uuid(x)
for handle in [0x19,0x1e,0x21]:assert attrs[handle][6:8]==bytes.fromhex('0229')
result={'charging':charging,'entry_matches_original':True,'no_omitted_allocatable_sections':True,'lcd_data_in_loadable_text':checks,'gatt_attributes':len(attrs),'qix_service_and_characteristics_valid':True,'hardware_tested':False}
Path(sys.argv[2]).write_text(json.dumps(result,indent=2)+'\n');print(json.dumps(result,indent=2))
