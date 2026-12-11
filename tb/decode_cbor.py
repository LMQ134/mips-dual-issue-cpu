# -*- coding: utf-8 -*-
# 解码 nscscc 评测 CBOR 追踪文件: 统计事件, 打印关键事件
# Event 1 = 指令追踪, 16 = UART, 90/91 = 阶段标记, 92 = 时钟配置
import sys, cbor2, struct

def fmt_inst(data):
    if len(data) < 12: return None
    cnt = struct.unpack('<I', data[0:4])[0]
    kind = struct.unpack('<I', data[4:8])[0]
    v = struct.unpack('<I', data[8:12])[0]
    return (cnt, kind, v)

def main(path):
    with open(path, 'rb') as f:
        raw = f.read()
    try:
        obj = cbor2.loads(raw)
    except Exception as e:
        print("decode fail:", e); return
    # 结构: 可能是 [ {config...}, [events...] ] 或 dict
    events = None
    if isinstance(obj, list):
        if len(obj) >= 2 and isinstance(obj[1], list):
            events = obj[1]
            print("header:", obj[0] if not isinstance(obj[0], list) else "list")
        else:
            events = obj
    elif isinstance(obj, dict):
        for k, v in obj.items():
            if isinstance(v, list) and v and isinstance(v[0], list):
                events = v
                print("key with events:", k); break
    if events is None:
        print("cannot locate events, top-level type:", type(obj))
        return
    print("total events:", len(events))
    # 统计
    from collections import Counter
    c = Counter()
    for ev in events:
        if isinstance(ev, list) and ev:
            c[ev[0]] += 1
    print("event types:", dict(c))
    # 打印时间线摘要: 每类关键事件前若干条 + 最后若干条
    inst_seq = []       # (index, cnt, kind, v)
    uarts = []
    marks = []
    for i, ev in enumerate(events):
        if not isinstance(ev, list) or not ev: continue
        t = ev[0]
        if t == 1:
            d = ev[1] if len(ev) > 1 else None
            r = fmt_inst(d) if isinstance(d, (bytes, bytearray)) else None
            if r: inst_seq.append((i,)+r)
        elif t == 16:
            uarts.append((i, ev[1] if len(ev)>1 else None))
        elif t in (90, 91, 92):
            marks.append((i, t, ev[1:] if len(ev)>1 else None))
    print("inst events:", len(inst_seq))
    if inst_seq:
        print("first 10 inst:", inst_seq[:10])
        print("last 10 inst:", inst_seq[-10:])
        # 统计 kind (1=取指?, 2=提交?)
        from collections import Counter as C2
        kinds = C2(k for _,_,k,_ in inst_seq)
        print("inst kinds:", dict(kinds))
        # PC 范围
        pcs = [v for _,_,_,v in inst_seq]
        print("PC min/max: %08x %08x" % (min(pcs), max(pcs)))
    print("uart events:", len(uarts), uarts[:10], "...", uarts[-5:] if uarts else "")
    print("marks:", marks[:10], "...", marks[-5:] if marks else "")
    # 时间: event 内可能含 t 字段? 打印前 3 个完整事件
    for ev in events[:3]:
        print("sample event:", ev)

if __name__ == '__main__':
    main(sys.argv[1])
