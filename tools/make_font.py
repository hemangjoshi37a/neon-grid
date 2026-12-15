# Neon Sans: Inter (SIL OFL 1.1) cut down to Latin, Greek and Cyrillic, with equal-width digits built in
import sys
from fontTools.ttLib import TTFont
from fontTools import subset
D=sys.argv[1]
for src,fam,style,w in [('Inter-Regular','Neon Sans','Regular',400),('Inter-SemiBold','Neon Sans','Bold',700),
                        ('InterDisplay-Regular','Neon Sans Display','Regular',400),('InterDisplay-SemiBold','Neon Sans Display','Bold',700)]:
    f=TTFont(f'{D}/{src}.otf'); g=f['GSUB'].table; m={}
    for r in g.FeatureList.FeatureRecord:
        if r.FeatureTag=='tnum':
            for i in r.Feature.LookupListIndex:
                for st in g.LookupList.Lookup[i].SubTable:
                    m.update(getattr(getattr(st,'ExtSubTable',st),'mapping',{}))
    for t in f['cmap'].tables:
        for c,n in list(t.cmap.items()):
            if chr(c) in '0123456789' and n in m: t.cmap[c]=m[n]
    o=subset.Options(); o.layout_features=['kern','mark','ccmp']; o.name_IDs=['*']; o.hinting=True
    s=subset.Subsetter(o); s.populate(unicodes=[*range(0x20,0x250),*range(0x370,0x530),*range(0x1e00,0x1f00),*range(0x2000,0x2070),*range(0x20a0,0x20c0),*range(0x2100,0x2200),0x2212,0x2248,0x2264,0x2265,0x221e]); s.subset(f)
    for i in (16,17,21,22,25): f['name'].removeNames(nameID=i)
    ps=fam.replace(' ','')+'-'+style
    for i,v in ((1,fam),(2,style),(3,ps+';neon-grid'),(4,f'{fam} {style}'),(6,ps)):
        f['name'].removeNames(nameID=i); f['name'].setName(v,i,3,1,0x409)
    c=f['CFF '].cff; c.fontNames=[ps]; td=c.topDictIndex[0]; td.FamilyName=fam; td.FullName=f'{fam} {style}'; td.Weight=style
    f['OS/2'].usWeightClass=w; b=style=='Bold'
    f['OS/2'].fsSelection=(f['OS/2'].fsSelection & ~0x61)|(0x20 if b else 0x40); f['head'].macStyle=1 if b else 0
    f.save(f'out/{ps}.otf'); print(ps,len(m),{f['hmtx'][f.getBestCmap()[ord(c)]][0] for c in '0123456789'})
