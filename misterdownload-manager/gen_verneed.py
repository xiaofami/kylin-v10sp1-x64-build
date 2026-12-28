#!/usr/bin/env python3
"""基于原始 deb 的 ELF 结构信息，重新生成干净的 .gnu.version_r（在 patchelf 处理后）。"""
import struct, sys
from elftools.elf.elffile import ELFFile

def gnu_hash(s):
    # ld.so 版本查表用 ELF hash (SysV)，不是 GNU hash
    h = 0
    for c in s.encode():
        h = (h << 4) + c
        g = h & 0xF0000000
        if g:
            h ^= g >> 24
        h &= ~g
    return h & 0xFFFFFFFF

def align(x, a):
    return (x + a - 1) & ~(a - 1)

# (符号 -> (文件, 版本))，只包含被降级/改写的符号
# 通过比较 orig 与 patchelf 之后的 dynsym 名字顺序无法保证一致，所以按符号名索引
# 解析原文件得到 符号名 -> (file, version)（仅限 2.32/2.33/2.34/2.35）
TARGET = {}

def load_target():
    from fixelf_targets import TARGET as T
    TARGET.update(T)

def build(orig_path, path):
    from fixelf_targets import TARGET as T
    # 原文件: 得到每个符号的旧版本与所属 file
    oel = ELFFile(open(orig_path, 'rb'))
    osecs = {s.name: s for s in oel.iter_sections()}
    ods, ogv, overr = osecs['.dynsym'], osecs['.gnu.version'], osecs['.gnu.version_r']
    other_file = {}; other_name = {}
    for v, auxs in overr.iter_versions():
        for a in auxs:
            other_file[a.entry['vna_other']] = v.name
            other_name[a.entry['vna_other']] = a.name
    # 原符号 名 -> (file, version)
    sym_ver = {}
    for i, s in enumerate(ods.iter_symbols()):
        if i == 0 or not s.name: continue
        vi = ogv.get_symbol(i).entry['ndx']
        if vi in other_name:
            sym_ver[s.name] = (other_file[vi], other_name[vi])

    # 新文件
    el = ELFFile(open(path, 'rb'))
    secs = {s.name: s for s in el.iter_sections()}
    ds, gv, verr, dyn = secs['.dynsym'], secs['.gnu.version'], secs['.gnu.version_r'], secs['.dynamic']
    dstr = secs['.dynstr']

    # 每个新符号: 目标 (file, version)
    need = {}   # (file, version) -> other 编号（沿用原编号，全局唯一）
    # 先收集原 verneed 中编号
    used = {}
    for v, auxs in verr.iter_versions():
        for a in auxs:
            used[(v.name, a.name)] = a.entry['vna_other']

    # 新符号 -> 目标对；决定保留哪些旧对
    sym_target = {}
    for i, s in enumerate(ds.iter_symbols()):
        if i == 0 or not s.name: continue
        # 只处理来自动态链接的未定义符号（有版本编号的）
        ndx = gv.get_symbol(i).entry['ndx']
        if not isinstance(ndx, int) or ndx in (0, 1):
            continue
        name = s.name
        # stub 改名后名字是 __mdm_xxx，通过 STUB 表反查
        base = name
        if name.startswith('__mdm_'):
            base = name[6:]
        if base in T:
            sym_target[i] = T[base]
        elif name in sym_ver:
            # 未发生版本降级的符号，沿用原版本
            sym_target[i] = sym_ver[name]

    # 需要出现在新 verneed 中的 (file, version) 集合：被引用的
    pairs = {}
    for i, (f, v) in sym_target.items():
        pairs[(f, v)] = None
    # 编号：尽量沿用原编号
    next_other = max(used.values()) + 1
    for key in pairs:
        if key in used:
            pairs[key] = used[key]
        else:
            pairs[key] = next_other
            next_other += 1

    # 修改 .gnu.version 数组，指向按目标对分配的编号
    data = bytearray(open(path, 'rb').read())
    for i, (f, v) in sym_target.items():
        struct.pack_into('<H', data, gv['sh_offset'] + i * 2, pairs[(f, v)])

    # 构造 dynstr 追加
    old_dynstr = bytes(dstr.data())
    add = bytearray()
    def intern(txt):
        needle = txt.encode() + b'\0'
        p = old_dynstr.find(needle)
        if p >= 0 and (p == 0 or old_dynstr[p-1] == 0):
            return p
        p = len(old_dynstr) + len(add)
        add.extend(needle)
        return p
    for (f, v) in pairs:
        intern(f); intern(v)

    # stub 符号改名：st_name 指向 __mdm_<name>
    from fixelf_targets import STUB_RENAME as _SR
    for i, s in enumerate(ds.iter_symbols()):
        if i == 0 or not s.name: continue
        ndx = gv.get_symbol(i).entry['ndx']
        if not isinstance(ndx, int) or ndx in (0, 1): continue
        if s.name in _SR:
            p = intern(_SR[s.name])
            struct.pack_into('<I', data, ds['sh_offset'] + i * ds['sh_entsize'], p)

    # 构造 verneed
    byfile = {}
    for (f, v), o in pairs.items():
        byfile.setdefault(f, []).append((v, o, gnu_hash(v)))
    files = sorted(byfile)
    table = bytearray()
    for fi, f in enumerate(files):
        ent = len(table); table.extend(b'\0' * 16)
        aux_start = len(table) - ent  # 相对本条目起点的偏移
        for ai, (v, o, h) in enumerate(byfile[f]):
            table.extend(struct.pack('<IHHII', h, 0, o, intern(v), 16 if ai < len(byfile[f])-1 else 0))
        struct.pack_into('<HHIII', table, ent, 1, len(byfile[f]), intern(f), aux_start,
                         (len(table) - ent) if fi < len(files)-1 else 0)

    new_dynstr = old_dynstr + bytes(add)

    # 追加到文件末尾
    loads = [ph for ph in el.iter_segments() if ph['p_type'] == 'PT_LOAD']
    last = loads[-1]
    delta = last['p_vaddr'] - last['p_offset']
    # 新区域放在最后一个 LOAD 之后，同时不能与后面的段重叠（patchelf 把 SHT 放在那）
    base = align(max(len(data), last['p_offset'] + last['p_filesz']), 0x1000)
    # 注意：patchelf 可能把新的 PHDR/segment 放在更高地址；取一个安全位置 = 当前文件末尾之后，
    # 并扩展最后一个 LOAD。这里要求最后一个 LOAD 的 p_offset + filesz == 文件末尾之前已对齐。
    data.extend(b'\0' * (base - len(data)))
    dynstr_off = base
    data.extend(new_dynstr)
    data.extend(b'\0' * (align(len(data), 16) - len(data)))
    verr_off = len(data)
    data.extend(table)
    end = align(len(data), 16)
    data.extend(b'\0' * (end - len(data)))

    # 更新 section headers
    shoff, shent, shnum = el['e_shoff'], el['e_shentsize'], el['e_shnum']
    shstr = secs['.shstrtab'].data()
    for i in range(shnum):
        o = shoff + i * shent
        nm_off = struct.unpack_from('<I', data, o)[0]
        nm = shstr[nm_off:shstr.index(b'\0', nm_off)].decode()
        if nm == '.dynstr':
            struct.pack_into('<Q', data, o + 0x10, dynstr_off + delta)
            struct.pack_into('<Q', data, o + 0x18, dynstr_off)
            struct.pack_into('<Q', data, o + 0x20, len(new_dynstr))
        elif nm == '.gnu.version_r':
            struct.pack_into('<Q', data, o + 0x10, verr_off + delta)
            struct.pack_into('<Q', data, o + 0x18, verr_off)
            struct.pack_into('<Q', data, o + 0x20, len(table))

    dyn_off = dyn['sh_offset']
    for i in range(dyn['sh_size'] // 16):
        o = dyn_off + i * 16
        tag, val = struct.unpack_from('<QQ', data, o)
        if tag == 0: break
        if tag == 5: struct.pack_into('<Q', data, o + 8, dynstr_off + delta)
        elif tag == 10: struct.pack_into('<Q', data, o + 8, len(new_dynstr))
        elif tag == 0x6ffffffe: struct.pack_into('<Q', data, o + 8, verr_off + delta)
        elif tag == 0x6fffffff: struct.pack_into('<Q', data, o + 8, len(files))

    phoff, phent = el['e_phoff'], el['e_phentsize']
    for pi, ph in enumerate(el.iter_segments()):
        if ph['p_type'] == 'PT_LOAD' and ph['p_offset'] == last['p_offset']:
            po = phoff + pi * phent
            new_filesz = len(data) - last['p_offset']
            struct.pack_into('<Q', data, po + 0x20, new_filesz)
            struct.pack_into('<Q', data, po + 0x28, new_filesz)
            break

    open(path, 'wb').write(data)
    print(f'{path}: verneed {len(files)} 组, 新表 @ {hex(verr_off + delta)}, 符号 {len(sym_target)}')

if __name__ == '__main__':
    build(sys.argv[1], sys.argv[2])
