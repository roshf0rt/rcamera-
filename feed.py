"""Generate metadata beside the local IPA. Does not publish files or start a server."""
import datetime,hashlib,json,plistlib,sys,zipfile
from urllib.parse import urlparse
from package import target,root,app_id,build

def write(base):
    parsed=urlparse(base)
    if parsed.scheme not in ('http','https') or not parsed.hostname or parsed.query or parsed.fragment:
        raise ValueError('Expected an HTTP(S) directory URL')
    with zipfile.ZipFile(target) as z:
        info=plistlib.loads(z.read(root+'Info.plist'))
    assert info['CFBundleIdentifier']==app_id and info['CFBundleVersion']==build
    date=datetime.datetime.fromtimestamp(target.stat().st_mtime,datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
    v=dict(version=info['CFBundleShortVersionString'],buildVersion=build,date=date,
           minOSVersion=info['MinimumOSVersion'],downloadURL=base.rstrip('/')+'/'+target.name,
           localizedDescription='Неофициальная сборка. Таблицы yCam и расширения для «Фото» и меню «Поделиться». Подпишите приложение вместе с расширениями.',
           size=target.stat().st_size)
    privacy={k[2:-len('UsageDescription')]:val for k,val in info.items() if k.startswith('NS') and k.endswith('UsageDescription')}
    app=dict(name=info['CFBundleDisplayName'],developerName='Personal build',bundleIdentifier=app_id,
             versions=[v],versionDate=v['date'],versionDescription=v['localizedDescription'],
             sha256=hashlib.sha256(target.read_bytes()).hexdigest(),appPermissions={'privacy':privacy},**v)
    obj=dict(name=app['name'],identifier=app_id+'.source',apps=[app],news=[])
    dest=target.with_name('source.json')
    dest.write_text(json.dumps(obj,ensure_ascii=False,indent=2)+'\n')
    record=json.loads(dest.read_bytes())['apps'][0]
    assert record['size']==target.stat().st_size and record['versions'][0]['downloadURL']==record['downloadURL']
    print(dest,record['downloadURL'],record['sha256'])
if __name__=='__main__':
    write(sys.argv[1] if len(sys.argv)>1 else 'http://127.0.0.1:8080/')
