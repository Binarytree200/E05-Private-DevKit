#!/usr/bin/env python3
"""Offline application packaging only. Never opens USB or emits flash commands."""
import hashlib,struct,binascii
SIZE=0x1000000
START,END,DATA,N=0x2000,0x112000,0x2100,1113664
BOOT_SHA='45d11c7a105e1e617e066b83326d7a6894d6f0ca9c8969864d429c1a850fb05a'
def sha(b):return hashlib.sha256(b).hexdigest()
def crc(b):return binascii.crc_hqx(b,0)
def crypt(image,key):
 out=bytearray(image)
 for off in range(START,DATA+N,32):
  k=key^((off-START)>>2)
  for pos in range(off,min(off+32,DATA+N)):
   out[pos]^=k&255;k=((k<<1)^(0x1021 if k&0x8000 else 0))&65535
 return out
def headers(p):
 for off in [START,START+32]:
  if crc(p[off+2:off+32])!=int.from_bytes(p[off:off+2],'little'):raise ValueError('header CRC')
 if crc(p[START+32:DATA+N])!=int.from_bytes(p[START+2:START+4],'little'):raise ValueError('parent CRC')
 if crc(p[DATA:DATA+N])!=int.from_bytes(p[START+34:START+36],'little'):raise ValueError('app CRC')
 parent=struct.unpack_from('<HHIIBBH16s',p,START);child=struct.unpack_from('<HHIIBBH16s',p,START+32)
 if parent[2:5]!=(0xc000100,N+256,0x83) or child[2:5]!=(256,N,0x82):raise ValueError('layout mismatch')
def plan(before,after):
 if len(before)!=SIZE or len(after)!=SIZE:raise ValueError('16 MiB required')
 if sha(before[:START])!=BOOT_SHA:raise ValueError('unverified recovery boot')
 if before[:START]!=after[:START] or before[DATA+N:]!=after[DATA+N:]:raise ValueError('protected region changed')
 sectors=[i for i in range(START,END,4096) if before[i:i+4096]!=after[i:i+4096]]
 # Commit metadata last. No boot sectors and no chip erase operations exist here.
 return [x for x in sectors if x!=START]+([START] if START in sectors else [])
def build(current,app,key):
 if not 0 <= key <= 65535:raise ValueError('invalid unit key')
 if not 0<len(app)<=N:raise ValueError('invalid app size')
 plan(current,current)
 plain=crypt(current,key);headers(plain)
 payload = app.ljust(N, b'\xff')
 plain[DATA:DATA+N] = payload
 # Updating the child header also changes the parent data checksum.
 ranges = [(START+34, DATA, DATA+N), (START+32, START+34, START+64),
           (START+2, START+32, DATA+N), (START, START+2, START+32)]
 for offset, begin, end in ranges:
  struct.pack_into('<H', plain, offset, crc(plain[begin:end]))
 candidate = bytes(crypt(plain, key))
 decoded = crypt(candidate, key)
 headers(decoded)
 if decoded[DATA:DATA+N] != payload:
  raise ValueError('application payload roundtrip failed')
 return candidate, plan(current, candidate)
