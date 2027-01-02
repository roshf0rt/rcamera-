import SwiftUI
import PhotosUI

@objc(YCStudioEntry)
@MainActor final class YCStudioEntry: NSObject, PHPickerViewControllerDelegate {
    private static let current = YCStudioEntry()
    private let defaults = UserDefaults.standard
    private let key = "YCStudio.auto"
    private let badge = UIButton(type:.custom)
    private var busy = false
    private var active: ExposureWindow?
    private var previous: String?
    private var awaiting: Task<Void,Never>?
    private weak var window: UIWindow?
    private weak var editor: UIViewController?
    private var canRead: Bool {
        [.authorized,.limited].contains(PHPhotoLibrary.authorizationStatus(for:.readWrite))
    }
    private var host: UIViewController? {
        var c = window?.rootViewController
        while let next = c?.presentedViewController,!next.isBeingDismissed {c = next}
        return c
    }
    @objc static func sceneActive() {
        DispatchQueue.main.asyncAfter(deadline:.now()+0.6) {current.activate()}
    }
    private func activate() {
        let scenes = UIApplication.shared.connectedScenes.compactMap {$0 as? UIWindowScene}
        guard UIApplication.shared.applicationState == .active,
              let w = scenes.first(where:{$0.activationState == .foregroundActive})?.windows
                .first(where:{$0.isKeyWindow && $0.windowLevel == .normal}) else {return}
        window = w
        if badge.allTargets.isEmpty {
            badge.addTarget(self,action:#selector(tap),for:.touchUpInside)
            badge.addGestureRecognizer(UILongPressGestureRecognizer(target:self,action:#selector(settings(_:))))
            badge.addGestureRecognizer(UIPanGestureRecognizer(target:self,action:#selector(move(_:))))
            badge.accessibilityLabel = "Редактор yCam"
            badge.accessibilityHint = "Удерживайте для настройки открытия после спуска"
            badge.layer.cornerCurve = .continuous
            badge.layer.cornerRadius = 21
            badge.layer.borderColor = UIColor.white.withAlphaComponent(0.2).cgColor
            badge.layer.borderWidth = 0.6
            badge.backgroundColor = UIColor(white:0.065,alpha:0.87)
            badge.titleLabel?.font = .systemFont(ofSize:16,weight:.bold)
            let nc = NotificationCenter.default
            nc.addObserver(self,selector:#selector(shutter(_:)),name:.init("Camera.CaptureMomentWillStart"),object:nil)
            for name in ["Camera.CaptureMomentDidEnd","Camera.CaptureCameraWorkDidFinish"] {
                nc.addObserver(self,selector:#selector(shutter(_:)),name:.init(name),object:nil)
            }
            nc.addObserver(self,selector:#selector(background),name:UIApplication.didEnterBackgroundNotification,object:nil)
            nc.addObserver(self,selector:#selector(cameraAppeared),name:.init("Camera.PageDidAppear"),object:nil)
        }
        if badge.superview !== w {
            badge.frame = CGRect(x:0,y:0,width:54,height:44)
            w.addSubview(badge)
        }
        position(left:defaults.bool(forKey:"YCStudio.left"),y:w.bounds.height*CGFloat(defaults.object(forKey:"YCStudio.y") as? Double ?? 0.52))
        w.bringSubviewToFront(badge)
        update()
    }
    @objc nonisolated private func cameraAppeared() {Task {@MainActor in self.activate()}}
    @objc private func background() {cancelWait()}
    private func cancelWait() {
        awaiting?.cancel()
        awaiting = nil
        active = nil
    }
    private func position(left:Bool,y:CGFloat) {
        guard let w = window else {return}
        let safe = w.safeAreaInsets
        badge.autoresizingMask = [left ? .flexibleRightMargin : .flexibleLeftMargin,.flexibleTopMargin]
        badge.center = CGPoint(x:left ? safe.left+36 : w.bounds.width-safe.right-36,
            y:min(max(safe.top+30,y),w.bounds.height-safe.bottom-34))
    }
    @objc private func move(_ sender:UIPanGestureRecognizer) {
        guard let w = window else {return}
        let point = sender.location(in:w)
        let left = point.x < w.bounds.midX
        position(left:left,y:point.y)
        if sender.state == .ended {
            defaults.set(left,forKey:"YCStudio.left")
            defaults.set(Double(badge.center.y/w.bounds.height),forKey:"YCStudio.y")
        }
    }
    private func update() {
        badge.setTitle(busy ? "…" : "yC",for:.normal)
        badge.setTitleColor(defaults.bool(forKey:key) && canRead ? .systemOrange : .white,for:.normal)
        badge.isEnabled = !busy
        badge.isHidden = editor != nil
    }
    @objc private func settings(_ gesture:UILongPressGestureRecognizer) {
        if gesture.state == .began {menu()}
    }
    @objc private func tap() {
        guard !busy else {return}
        cancelWait()
        if defaults.object(forKey:key) == nil {menu()} else {pick()}
    }
    private func menu() {
        guard !busy,let host,!(host is UIAlertController) else {return}
        cancelWait()
        let enabled = defaults.bool(forKey:key) && canRead
        let sheet = UIAlertController(title:"yC Studio",message:"Снимайте штатной кнопкой камеры. После сохранения открывать кадр для обработки? Для пары RAW + JPEG используется DNG. Удерживайте yC, чтобы изменить настройку.",preferredStyle:.actionSheet)
        sheet.popoverPresentationController?.sourceView = badge
        sheet.popoverPresentationController?.sourceRect = badge.bounds
        sheet.addAction(UIAlertAction(title:enabled ? "Отключить открытие после спуска" : "Открывать после спуска",style:.default) {_ in
            Task { @MainActor in
                if enabled {self.defaults.set(false,forKey:self.key)} else {
                    _ = await PHPhotoLibrary.requestAuthorization(for:.readWrite)
                    self.defaults.set(self.canRead,forKey:self.key)
                    if !self.canRead {self.problem("Для автоматического открытия нужен доступ к снимкам. Нажмите yC для выбора вручную.")}
                }
                self.update()
            }
        })
        sheet.addAction(UIAlertAction(title:"Выбрать снимок",style:.default) {_ in
            if self.defaults.object(forKey:self.key) == nil {self.defaults.set(false,forKey:self.key)}
            DispatchQueue.main.asyncAfter(deadline:.now()+0.45) {self.pick()}
        })
        sheet.addAction(UIAlertAction(title:"Отмена",style:.cancel))
        host.present(sheet,animated:true)
    }

    @objc nonisolated private func shutter(_ event:Notification) {
        let isStart = event.name.rawValue == "Camera.CaptureMomentWillStart"
        let now = Date()
        DispatchQueue.main.async {self.handle(isStart,now)}
    }
    private func handle(_ isStart:Bool,_ time:Date) {
        guard defaults.bool(forKey:key),canRead,!busy,editor == nil,UIApplication.shared.applicationState == .active else {return}
        if isStart {
            cancelWait()
            active = ExposureWindow(start:time)
            return
        }
        guard active?.end == nil else {return}
        active?.finish(at:time)
        guard let shot = active, shot.end != nil else {return}
        let previous = self.previous
        awaiting = Task {
            for delay in [750,350,500,700,1000,1300,1800,2200] {
                try? await Task.sleep(nanoseconds:UInt64(delay)*1_000_000)
                guard !Task.isCancelled, self.active?.id == shot.id else {return}
                let match = await Task.detached { Self.lookup(shot,previous) }.value
                guard !Task.isCancelled, self.active?.id == shot.id else {return}
                if let (id,photo) = match {
                    self.active = nil
                    self.previous = id
                    self.open {try await RollItem.fetch(photo)}
                    return
                }
            }
            self.active = nil
            self.badge.setTitle("yC ?",for:.normal)
        }
    }
    nonisolated private static func lookup(_ shot:ExposureWindow,_ previous:String?) -> (String,PHAssetResource)? {
        guard let end = shot.end else {return nil}
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format:"creationDate >= %@ AND creationDate <= %@",shot.start.addingTimeInterval(-0.15) as NSDate,end.addingTimeInterval(2) as NSDate)
        options.fetchLimit = 12
        var rows = [(String,Date)]()
        var assets = [String:PHAsset]()
        PHAsset.fetchAssets(with:.image,options:options).enumerateObjects { asset,_,_ in
            guard let date = asset.creationDate,!asset.mediaSubtypes.contains(.photoScreenshot) else {return}
            rows.append((asset.localIdentifier,date))
            assets[asset.localIdentifier] = asset
        }
        guard let id = shot.select(rows,excluding:previous),let asset = assets[id],
              let photo = RollItem.resource(asset) else {return nil}
        return (id,photo)
    }
    private func pick() {
        guard !busy,let host,!(host is UIAlertController) else {return}
        var config = PHPickerConfiguration(photoLibrary:.shared())
        config.filter = .images
        config.selectionLimit = 1
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration:config)
        picker.delegate = self
        badge.isHidden = true
        picker.isModalInPresentation = true
        host.present(picker,animated:true)
    }
    func picker(_ picker:PHPickerViewController,didFinishPicking results:[PHPickerResult]) {
        picker.dismiss(animated:true) {
            self.update()
            if let picked = results.first {self.open {try await RollItem.fetch(picked)}}
        }
    }
    private func open(_ fetch:@escaping () async throws -> RollItem) {
        guard !busy,editor == nil else {return}
        busy = true
        update()
        Task {
            defer {busy = false;update()}
            do {
                let item = try await fetch()
                guard UIApplication.shared.applicationState == .active,let host,!(host is UIAlertController),
                      !host.isBeingPresented,!host.isBeingDismissed else {try? FileManager.default.removeItem(at:item.url);return}
                let screen = Editor(item:item) {
                    self.editor?.dismiss(animated:true) {
                        self.editor = nil
                        self.update()
                        Task {await Studio.shared.releasePreview(); try? FileManager.default.removeItem(at:item.url)}
                    }
                }
                let page = UIHostingController(rootView:screen.preferredColorScheme(.dark).tint(.orange))
                page.modalPresentationStyle = .fullScreen
                editor = page
                host.present(page,animated:true)
            } catch {problem(error.localizedDescription)}
        }
    }
    private func problem(_ msg:String) {
        let alert = UIAlertController(title:"yC Studio",message:msg,preferredStyle:.alert)
        alert.addAction(UIAlertAction(title:"OK",style:.default))
        host?.present(alert,animated:true)
    }
}
