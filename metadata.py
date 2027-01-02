import plistlib,sys,pathlib
name=sys.argv[1]
photos=name=='YCPhotos'
assert name in ['YCPhotos','YCAction']
props=dict(NSExtensionPointIdentifier='com.apple.photo-editing' if photos else 'com.apple.ui-services',
           NSExtensionPrincipalClass=name+'.FilterController',
           NSExtensionAttributes={'PHSupportedMediaTypes':['Image']} if photos else
              {'NSExtensionActivationRule':{'NSExtensionActivationSupportsImageWithMaxCount':1}})
data=dict(CFBundleName=name,CFBundleDevelopmentRegion='en',CFBundleInfoDictionaryVersion='6.0',
          CFBundlePackageType='XPC!',CFBundleExecutable=name,CFBundleDisplayName='yCam Color',
          CFBundleIdentifier='com.roshf0rt.godoxycam.'+name,CFBundleShortVersionString='1.3.3',
          CFBundleVersion='2026122502',MinimumOSVersion='18.0',UIDeviceFamily=[1,2],CFBundleSupportedPlatforms=['iPhoneOS'],
          NSPhotoLibraryAddUsageDescription='Сохранение обработанной копии в Фото.',NSExtension=props)
(pathlib.Path('Build')/(name+'.appex')/'Info.plist').write_bytes(plistlib.dumps(data,fmt=plistlib.FMT_BINARY))
