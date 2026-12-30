# The headings' font: Open Runde Bold (SIL OFL 1.1) a little heavier and tighter, cut to Latin letters.
# Needs: pip install fonttools brotli skia-pathops
# python3 kite-rounded.py OpenRunde-Bold.otf kite-rounded.woff2 <heavier> <tracking> <space> <scale>   (in em)
import sys, pathops
from fontTools.ttLib import TTFont
from fontTools import subset
from fontTools.pens.t2CharStringPen import T2CharStringPen
src, out, grow, track, space, scale = sys.argv[1], sys.argv[2], *map(float, sys.argv[3:7])
o = subset.Options(); o.layout_features = ['kern','tnum','ccmp','mark','mkmk']; o.flavor=None; o.name_IDs=['*']; o.hinting=False; o.desubroutinize=True
f = TTFont(src); s = subset.Subsetter(o)
s.populate(unicodes=[*range(0x20,0x7f),*range(0xa0,0x180),0x2013,0x2014,0x2018,0x2019,0x201a,0x201c,0x201d,0x201e,0x2022,0x2026,0x20ac,0x2122,0x2190,0x2191,0x2192,0x2193,0x2212])
s.subset(f)
upm = f['head'].unitsPerEm; g = round(grow*upm); gs = f.getGlyphSet(); cff = f['CFF '].cff; top = cff.topDictIndex[0]
cmap = f.getBestCmap(); spaces = {cmap[c] for c in (0x20,0xa0) if c in cmap}
new = {}
for name in f.getGlyphOrder():
    adv, lsb = f['hmtx'][name]
    p = pathops.Path(); gs[name].draw(p.getPen(glyphSet=gs))
    if g and len(list(p.segments)):
        p.simplify(); q = pathops.Path(p); q.stroke(2*g, pathops.LineCap.ROUND_CAP, pathops.LineJoin.ROUND_JOIN, 4)
        q.convertConicsToQuads()
        p = pathops.op(p, q, pathops.PathOp.UNION)
    if adv: adv = round(adv + (track + (space if name in spaces else 0))*upm)
    new[name] = (adv, p)
cs = top.CharStrings; priv = top.Private
for name,(adv,p) in new.items():
    pen = T2CharStringPen(adv, gs)
    # quadratic to cubic through the pen's own qCurveTo
    p.draw(pen)
    c = pen.getCharString(private=priv, globalSubrs=cff.GlobalSubrs); cs[name] = c
    b = p.bounds if len(list(p.segments)) else (0,0,0,0)
    f['hmtx'][name] = (adv, round(b[0]))
priv.defaultWidthX = priv.nominalWidthX = 0
for name,(adv,p) in new.items():
    pen = T2CharStringPen(adv, gs); p.draw(pen); cs[name] = pen.getCharString(private=priv, globalSubrs=cff.GlobalSubrs)
u = round(upm/scale); f['head'].unitsPerEm = u
if hasattr(top,'FontMatrix'): top.FontMatrix = [1/u,0,0,1/u,0,0]
a, d = round(.967*u), round(.211*u)
f['hhea'].ascent, f['hhea'].descent, f['hhea'].lineGap = a, -d, 0
os2 = f['OS/2']; os2.sTypoAscender, os2.sTypoDescender, os2.sTypoLineGap, os2.usWinAscent, os2.usWinDescent = a, -d, 0, a, d
os2.usWeightClass = 800
for n in f['name'].names:
    t = {1:'Kite Rounded',3:'KiteRounded-ExtraBold',4:'Kite Rounded ExtraBold',6:'KiteRounded-ExtraBold',16:'Kite Rounded',17:'ExtraBold',2:'Regular'}.get(n.nameID)
    if t: n.string = t
cff.fontNames = ['KiteRounded-ExtraBold']; top.FamilyName='Kite Rounded'; top.FullName='Kite Rounded ExtraBold'
f.flavor='woff2'; f.save(out); print(out)
