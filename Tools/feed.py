"""Check the unsigned device package and generate the independent source."""
import datetime, hashlib, json, pathlib, plistlib, subprocess, zipfile

root = pathlib.Path(__file__).resolve().parents[1]
dist = root / 'dist'
package = dist / 'LumaA2.ipa'
with zipfile.ZipFile(package) as ipa:
    folder = 'Payload/LumaA2.app/'
    assert not ipa.testzip()
    info = plistlib.loads(ipa.read(folder+'Info.plist'))
    assert info['CFBundleIdentifier'] == 'com.roshf0rt.lumaa2'
    assert info['MinimumOSVersion'] == '17.0'
    for k in ('NSCameraUsageDescription','NSBluetoothAlwaysUsageDescription','NSPhotoLibraryAddUsageDescription'):
        assert info[k]
    for f in ('LumaA2','default.metallib','Assets.car','NOTICE.txt','COSCAM-License.txt'):
        assert len(ipa.read(folder+f)) > 0
    for table in ('PrintA.bin','PrintB.bin'):
        assert ipa.read(folder+table) == (root/'App'/table).read_bytes()
    print(info['CFBundleDisplayName'],info['CFBundleShortVersionString'],info['CFBundleVersion'],info['MinimumOSVersion'])
def git(*args):
    return subprocess.check_output(['git',*args],cwd=root).decode().strip()
assert git('rev-parse','HEAD:dist/LumaA2.ipa') == git('hash-object','dist/LumaA2.ipa')
base = 'https://raw.githubusercontent.com/roshf0rt/rcamera-/'
ref = git('log','-1','--format=%H','--','dist/LumaA2.ipa')
published = datetime.datetime.fromtimestamp(int(git('show','-s','--format=%ct',ref)),datetime.timezone.utc)
icon = base + ref + '/dist/icon.png'
url = base + ref + '/dist/LumaA2.ipa'
note = 'Поиск по имени, сервисам BLE и подключениям iOS. Журнал поиска и проверка профиля. Возврат к автоэкспозиции после A2, короткие выдержки без вспышки и предупреждение о пересвете. Ручная синхронизация одной Godox A2 экспериментальная, без TTL. Bayer RAW на совместимых устройствах, JPEG, импорт снимков, Crossover, коррекция света и цвета, зерно и ореол. Требуется собственная подпись.'
name = 'Luma A2'
ver = dict(version=info['CFBundleShortVersionString'],buildVersion=info['CFBundleVersion'],
           date=published.strftime('%Y-%m-%dT%H:%M:%SZ'),localizedDescription=note,downloadURL=url,
           size=package.stat().st_size,minOSVersion=info['MinimumOSVersion'])
app = dict(name=name,bundleIdentifier=info['CFBundleIdentifier'],developerName='roshf0rt',
           iconURL=icon,subtitle='Камера RAW и редактор',tintColor='FFAB36',
           versions=[ver],versionDate=ver['date'],versionDescription=note,
           sha256=hashlib.sha256(package.read_bytes()).hexdigest(),**ver)
app['appPermissions'] = {'entitlements':[], 'privacy':{key:info['NS'+key+'UsageDescription'] for key in ('Camera','BluetoothAlways','PhotoLibraryAdd')}}
feed = dict(name=name,identifier=app['bundleIdentifier']+'.source',
            subtitle='iPhone · Godox A2 · RAW',iconURL=icon,tintColor='FFAB36',apps=[app],news=[])
(dist/'source.json').write_text(json.dumps(feed,ensure_ascii=False,indent=2)+'\n')
print(url, ver['size'], app['sha256'])
