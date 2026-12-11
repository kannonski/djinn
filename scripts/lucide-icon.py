#!/usr/bin/env python3
# Prints Lucide icons as lines for ICONS in web/src/lib/icons.ts, each one's
# elements merged into one path:  scripts/lucide-icon.py music headphones
import re, sys, urllib.request, xml.etree.ElementTree as ET
URL = 'https://unpkg.com/lucide-static@0.460.0/icons/{}.svg'
NAMES = sys.argv[1:]
num = r'-?(?:\d+\.?\d*|\.\d+)(?:e-?\d+)?'
def f(x): return ('%.3f' % float(x)).rstrip('0').rstrip('.')
def fix_m(d):
    d = d.strip()
    if not d.startswith('m'): return d
    nums = re.match(r'm\s*(' + num + r')[\s,]*(' + num + r')(.*)', d, re.S)
    x, y, rest = nums.groups()
    rest = rest.strip()
    if rest and not rest[0].isalpha(): rest = 'l' + rest
    return f'M{x} {y}{rest}'
def el(e):
    t = e.tag.split('}')[1]; a = e.attrib
    if t == 'path': return fix_m(a['d'])
    if t == 'circle':
        cx, cy, r = (float(a[k]) for k in ('cx', 'cy', 'r'))
        return f'M{f(cx-r)} {f(cy)}a{f(r)} {f(r)} 0 1 0 {f(2*r)} 0a{f(r)} {f(r)} 0 1 0 {f(-2*r)} 0'
    if t == 'ellipse':
        cx, cy, rx, ry = (float(a[k]) for k in ('cx', 'cy', 'rx', 'ry'))
        return f'M{f(cx-rx)} {f(cy)}a{f(rx)} {f(ry)} 0 1 0 {f(2*rx)} 0a{f(rx)} {f(ry)} 0 1 0 {f(-2*rx)} 0'
    if t == 'line': return f"M{a['x1']} {a['y1']}L{a['x2']} {a['y2']}"
    if t in ('polyline', 'polygon'):
        p = re.findall(num, a['points'])
        return f'M{p[0]} {p[1]}L' + ' '.join(p[2:]) + ('Z' if t == 'polygon' else '')
    if t == 'rect':
        x, y, w, h = (float(a.get(k, 0)) for k in ('x', 'y', 'width', 'height'))
        rx = float(a.get('rx', a.get('ry', 0))); ry = float(a.get('ry', rx))
        if not rx: return f'M{f(x)} {f(y)}h{f(w)}v{f(h)}h{f(-w)}Z'
        return (f'M{f(x+rx)} {f(y)}h{f(w-2*rx)}a{f(rx)} {f(ry)} 0 0 1 {f(rx)} {f(ry)}v{f(h-2*ry)}'
                f'a{f(rx)} {f(ry)} 0 0 1 {f(-rx)} {f(ry)}h{f(-(w-2*rx))}a{f(rx)} {f(ry)} 0 0 1 {f(-rx)} {f(-ry)}'
                f'v{f(-(h-2*ry))}a{f(rx)} {f(ry)} 0 0 1 {f(rx)} {f(-ry)}Z')
    raise ValueError(t)
out = []
for n in NAMES:
    svg = urllib.request.urlopen(urllib.request.Request(URL.format(n), headers={'User-Agent': 'seyir-icons'}), timeout=15).read().decode()
    root = ET.fromstring(re.sub(r'<!--.*?-->', '', svg, flags=re.S))
    out.append((n, ''.join(el(e) for e in root)))
for n, d in out: print(f"  '{n}': '{d}',")
