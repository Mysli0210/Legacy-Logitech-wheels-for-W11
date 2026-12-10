#!/usr/bin/env python3
"""Generates wheel-registry.json from Logitech's wmjoyhid.inf.

Collects the AddReg sections each wheel's install section uses, expands the
INF %strings%, and rewrites the DLL paths to {INSTALLDIR}. Only the registry
values are kept: no services, no files, no kernel drivers.

    python3 gen_registry.py ../../wmjoyhid.inf > ../wheel-registry.json
"""
import json, re, sys

WHEELS = {  # install section -> PID it registers
    "DFInst": "C294", "DFPInst": "C298", "G25Inst": "C299", "DFGTInst": "C29A", "SNWInst": "C29B",
}
ROOTS = {"HKLM": "HKLM", "HKCR": "HKLM\\SOFTWARE\\Classes"}

def sections(text):
    out, cur = {}, None
    for raw in text.splitlines():
        # Strip ';' comments, but not a ';' inside quotes.
        line = re.sub(r'\s*;(?=(?:[^"]*"[^"]*")*[^"]*$).*$', "", raw).strip()
        if not line: continue
        m = re.match(r"^\[(.+)\]$", line)
        if m:
            cur = m.group(1).strip(); out.setdefault(cur, []); continue
        if cur is not None: out[cur].append(line)
    return out

def strings(sec):
    d = {}
    for line in sec:
        k, _, v = line.partition("=")
        d[k.strip().lower()] = v.strip().strip('"')
    return d

def expand(s, strs):
    def rep(m):
        k = m.group(1)
        if k in ("10", "11"): return "%" + k + "%"
        return strs[k.lower()]
    return re.sub(r"%([^%]+)%", rep, s)

def split_fields(line):
    return [f.strip() for f in re.findall(r'(?:"[^"]*"|[^,])+|(?<=,)(?=,)|(?<=,)$|^(?=,)', line)]

def main(path):
    text = open(path, encoding="utf-8-sig", errors="replace").read()
    secs = sections(text)
    strs = strings(secs["Strings"])
    entries, seen = [], set()
    for inst, pid in WHEELS.items():
        addreg = [l for l in secs[inst] if l.lower().startswith("addreg")]
        names = [n.strip() for l in addreg for n in l.split("=", 1)[1].split(",")]
        for name in names:
            for line in secs[name]:
                f = split_fields(line)
                f += [""] * (5 - len(f))
                root, key, val, flags = f[0], expand(f[1], strs), expand(f[2].strip('"'), strs), f[3] or "0"
                data = f[4:]
                fl = int(flags, 0)
                if fl & 0x1 and not fl & 0x10000:
                    typ, value = "Binary", [int(b, 16) for b in data if b]
                elif fl == 0x10001:
                    typ, value = "DWord", int(data[0], 0)
                elif fl == 0:
                    typ, value = "String", expand(data[0].strip('"'), strs) if data and data[0] else ""
                else:
                    raise SystemExit(f"unhandled flags {flags} in [{name}]: {line}")
                if typ == "String":
                    value = re.sub(r"(?i)^%11%\\WmJoyFrc\.dll$", r"{INSTALLDIR}\\wmjoyfrc.dll", value)
                    value = re.sub(r"(?i)^%10%\\SysWow64\\WmJoyF32\.dll$", r"{INSTALLDIR}\\wmjoyf32.dll", value)
                    if "%" in value: raise SystemExit(f"unexpanded value in [{name}]: {line}")
                key = ROOTS[root] + "\\" + key.replace("Wow6432Node", "WOW6432Node")
                ident = (key.lower(), val.lower())
                if ident in seen: continue
                seen.add(ident)
                entries.append({"Key": key, "Name": val, "Type": typ, "Value": value, "Pid": pid})
    json.dump(entries, sys.stdout, indent=1)

main(sys.argv[1])
