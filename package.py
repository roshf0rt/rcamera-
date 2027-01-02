"""Repackage a personal Godox Camera 1.3.3 copy with color data and iOS extensions."""
import copy, hashlib, json, plistlib, sys, zipfile
from pathlib import Path
from tables import convert, atlas

root='Payload/GodoxCamera.app/'
app_id='com.roshf0rt.godoxycam'
build='2026122502'
exts=['YCPhotos','YCAction']
target=Path('dist/Godox-yCam-1.3.3-02.ipa')
meta=root+'BEFilterData.json'

def package(godox, ycam, extensions):
    target.parent.mkdir(exist_ok=True)
    colors=convert(ycam)
    app=plistlib.loads(godox.read(root+'Info.plist'))
    assert app['CFBundleIdentifier']=='com.godox.camera' and app['CFBundleShortVersionString']=='1.3.3'
    manifest=json.loads(godox.read(meta))
    group=next(g for g in manifest if g['title']=='tab_portrait')
    changed={}
    added={}
    # Keep known, preconfigured card paths. Preserve the three old items as extra cards.
    for index,name in enumerate(['Balance','Normal','Reverse']):
        card=group['childrens'][index]
        path=card['filterPath']
        assert path==['Filter_9125911','Filter_10649375','Filter_10649376'][index]
        previous=copy.deepcopy(card)
        previous['filterPath']=path+'_Original'
        group['childrens'].append(previous)
        prefix=root+'FilterResource.bundle/Filter/'+path+'/'
        for n in godox.namelist():
            if n.startswith(prefix) and not n.endswith('/'):
                added[n.replace('/'+path+'/','/'+previous['filterPath']+'/')]=godox.read(n)
        assert godox.read(prefix+'filter/filter.png')[:8]==b'\x89PNG\r\n\x1a\n'
        changed[prefix+'filter/filter.png']=atlas(colors[name])
        card['title']=card['name']='yCam '+name
    changed[meta]=json.dumps(manifest,ensure_ascii=False,indent=2).encode()
    for item in godox.namelist():
        if item==root+'Info.plist' or item.endswith('.appex/Info.plist'):
            p=plistlib.loads(godox.read(item))
            assert p['CFBundleIdentifier'].startswith('com.godox.camera')
            p['CFBundleIdentifier']=p['CFBundleIdentifier'].replace('com.godox.camera',app_id,1)
            p['CFBundleVersion']=build
            if item==root+'Info.plist':
                p['CFBundleDisplayName']='Godox × yCam'
                p.setdefault('NSPhotoLibraryAddUsageDescription','Сохранение обработанной копии в Фото.')
            changed[item]=plistlib.dumps(p,fmt=plistlib.FMT_BINARY)
        if item.endswith('.lproj/InfoPlist.strings') and item.count('/')==3:
            d=plistlib.loads(godox.read(item))
            if 'CFBundleDisplayName' in d or 'CFBundleName' in d:
                d['CFBundleDisplayName']='Godox × yCam'
                changed[item]=plistlib.dumps(d,fmt=plistlib.FMT_BINARY)
    for ext in exts:
        prefix=ext+'.appex/'
        plug=root+'PlugIns/'+prefix
        info=plistlib.loads(extensions.read(prefix+'Info.plist'))
        assert info['CFBundleIdentifier']==app_id+'.'+ext and info['CFBundleVersion']==build
        assert extensions.read(prefix+ext)[:4]==b'\xcf\xfa\xed\xfe'
        for name in ['Normal','Reverse']:
            added[plug+name+'.rgba']=colors[name].tobytes()
    with zipfile.ZipFile(target,'w',compression=zipfile.ZIP_DEFLATED,compresslevel=5) as out:
        for i in godox.infolist():
            if i.filename.startswith(root+'_CodeSignature/') or not i.filename.startswith('Payload/'):
                continue
            data=changed[i.filename] if i.filename in changed else godox.read(i)
            out.writestr(copy.copy(i),data)
        for name,data in added.items():
            out.writestr(name,data)
        for ext in exts:
            for leaf in [ext,'Info.plist']:
                entry=ext+'.appex/'+leaf
                info=copy.copy(extensions.getinfo(entry))
                info.filename=root+'PlugIns/'+entry
                out.writestr(info,extensions.read(entry))
    with zipfile.ZipFile(target) as ipa:
        assert ipa.testzip() is None
        assert len(ipa.namelist())==len(set(ipa.namelist()))
        for name in ipa.namelist():
            if name in changed or name in added: continue
            if name in godox.NameToInfo:
                assert ipa.getinfo(name).CRC==godox.getinfo(name).CRC
        for leaf in ['GodoxCamera','Frameworks/TTLKit.framework/TTLKit','Frameworks/CameraSyncKit.framework/CameraSyncKit']:
            assert ipa.read(root+leaf)==godox.read(root+leaf)
        for ext in exts:
            assert (ipa.getinfo(root+'PlugIns/'+ext+'.appex/'+ext).external_attr>>16)&0o111
            for name in ('Normal','Reverse'):
                assert ipa.read(root+'PlugIns/'+ext+'.appex/'+name+'.rgba')==colors[name].tobytes()
        for name,data in changed.items():
            assert ipa.read(name)==data
        print(target,target.stat().st_size,hashlib.sha256(target.read_bytes()).hexdigest())

if __name__=='__main__':
    with zipfile.ZipFile(sys.argv[1]) as godox,zipfile.ZipFile(sys.argv[2]) as ycam,zipfile.ZipFile(sys.argv[3]) as extensions:
        package(godox,ycam,extensions)
