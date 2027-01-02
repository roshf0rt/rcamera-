import UIKit
import PhotosUI
import UniformTypeIdentifiers

@objc(A2RollEntry)
@MainActor final class A2RollEntry: NSObject, PHPickerViewControllerDelegate, UIDocumentPickerDelegate {
    private static let current = A2RollEntry()
    private let defaults = UserDefaults.standard
    private let key = "a2Roll.startDate"
    private let direct = "a2Roll.direct"
    private let badge = UIButton(type:.custom)
    private var working = false
    private weak var window: UIWindow?
    private var host: UIViewController? {
        var c = window?.rootViewController
        while let next = c?.presentedViewController, !next.isBeingDismissed {c = next}
        return c
    }
    @objc static func sceneActive() {
        DispatchQueue.main.asyncAfter(deadline:.now()+0.55) {current.activate()}
    }
    private func activate() {
        guard UIApplication.shared.applicationState == .active else {return}
        let scenes = UIApplication.shared.connectedScenes.compactMap {$0 as? UIWindowScene}
        guard let w = scenes.first(where:{$0.activationState == .foregroundActive})?.windows
            .first(where:{$0.isKeyWindow && $0.windowLevel == .normal}) else {return}
        window = w
        if badge.superview !== w {
            if badge.allTargets.isEmpty {
                badge.addTarget(self,action:#selector(tap),for:.touchUpInside)
                badge.addGestureRecognizer(UILongPressGestureRecognizer(target:self,action:#selector(settings(_:))))
                badge.addGestureRecognizer(UIPanGestureRecognizer(target:self,action:#selector(move(_:))))
                badge.accessibilityLabel = "Съёмка с Godox A2"
                badge.accessibilityHint = "Удерживайте для импорта DNG и настроек"
                badge.autoresizingMask = [.flexibleLeftMargin,.flexibleTopMargin]
                badge.layer.cornerCurve = .continuous
                badge.layer.cornerRadius = 21
                badge.layer.borderColor = UIColor.white.withAlphaComponent(0.18).cgColor
                badge.layer.borderWidth = 0.6
                badge.backgroundColor = UIColor(white:0.065,alpha:0.87)
                badge.tintColor = .systemOrange
                badge.setTitleColor(.systemOrange,for:.normal)
                badge.titleLabel?.font = .systemFont(ofSize:14,weight:.semibold)
                badge.setTitle(" A2",for:.normal)
                badge.setImage(UIImage(systemName:"bolt.fill",withConfiguration:UIImage.SymbolConfiguration(pointSize:13)),for:.normal)
            }
            badge.frame = CGRect(x:w.bounds.width-78,y:w.bounds.height*0.57,width:66,height:44)
            w.addSubview(badge)
            position(onLeft:defaults.bool(forKey:"a2Roll.left"), y:w.bounds.height*(defaults.object(forKey:"a2Roll.y") as? Double ?? 0.57))
        }
        w.bringSubviewToFront(badge)
        guard !working,let start = defaults.object(forKey:key) as? Date else {return}
        defaults.removeObject(forKey:key)
        let end = Date()
        guard (0...1800).contains(end.timeIntervalSince(start)) else {return}
        switch PHPhotoLibrary.authorizationStatus(for:.readWrite) {
        case .authorized, .limited: findPhotos(start,end)
        default: picker()
        }
    }
    private func position(onLeft:Bool, y:CGFloat) {
        guard let w = window else {return}
        let safe = w.safeAreaInsets
        badge.center = CGPoint(x:onLeft ? safe.left+43 : w.bounds.width-safe.right-43,
            y:min(max(safe.top+30,y),w.bounds.height-safe.bottom-34))
    }
    @objc private func move(_ sender:UIPanGestureRecognizer) {
        guard let w = window else {return}
        let point = sender.location(in:w)
        let left = point.x < w.bounds.midX
        position(onLeft:left,y:point.y)
        if sender.state == .ended {
            defaults.set(left,forKey:"a2Roll.left")
            defaults.set(Double(badge.center.y/w.bounds.height),forKey:"a2Roll.y")
        }
    }
    @objc private func settings(_ gesture:UILongPressGestureRecognizer) {
        if gesture.state == .began {menu()}
    }
    @objc private func tap() {
        if defaults.bool(forKey:direct) {launch()} else {menu()}
    }
    private func sheet(_ title:String,_ message:String) -> UIAlertController {
        let c = UIAlertController(title:title,message:message,preferredStyle:.actionSheet)
        c.popoverPresentationController?.sourceView = badge
        c.popoverPresentationController?.sourceRect = badge.bounds
        c.addAction(UIAlertAction(title:"Отмена",style:.cancel))
        return c
    }
    private func choice(_ name:String,_ block:@escaping ()->Void) -> UIAlertAction {
        UIAlertAction(title:name,style:.default) {_ in
            DispatchQueue.main.asyncAfter(deadline:.now()+0.4) {block()}
        }
    }
    private func menu() {
        guard !working else {return}
        let c = sheet("Godox A2","Выберите RAW в Godox Camera. Снимите с A2 и вернитесь в yCam. Для выбора кадров удерживайте кнопку A2. Кнопку можно перемещать.")
        c.addAction(choice("Снять с A2") {self.launch()})
        c.addAction(choice("Выбрать RAW из «Фото»") {self.picker()})
        c.addAction(choice("Открыть DNG из «Файлов»") {self.files()})
        let enabled = defaults.bool(forKey:direct)
        c.addAction(choice(enabled ? "Показывать меню при нажатии" : "Открывать Godox одним касанием") {
            self.defaults.set(!enabled,forKey:self.direct)
        })
        host?.present(c,animated:true)
    }
    private func launch() {
        defaults.set(Date(),forKey:key)
        UIApplication.shared.open(URL(string:"godoxcamera://")!) {ok in
            if !ok {
                self.defaults.removeObject(forKey:self.key)
                self.notice("Не удалось открыть Godox Camera","Установите Godox Camera с поддержкой A2. Уже снятый DNG можно импортировать через меню A2.")
            }
        }
    }
    private func busy(_ on:Bool) {
        working = on
        badge.isEnabled = !on
        badge.setTitle(on ? " …" : " A2",for:.normal)
    }
    private func findPhotos(_ start:Date,_ end:Date) {
        busy(true)
        Task {
            let recent = await Task.detached {Album.recent(from:start,until:end)}.value
            busy(false)
            let message = recent.isEmpty
                ? "Новых DNG не видно. Проверьте формат RAW и сохранение в «Фото». Можно выбрать оригинал вручную."
                : "В «Фото» за время съёмки найдено DNG: \(recent.count). В выборку могут попасть и другие кадры за это время."
            let c = sheet("Вернуться к обработке",message)
            if !recent.isEmpty {
                c.addAction(choice("Добавить в yCam · \(recent.count)") {self.add(recent)})
            }
            c.addAction(choice("Выбрать вручную") {self.picker()})
            c.addAction(choice("Открыть DNG из «Файлов»") {self.files()})
            host?.present(c,animated:true)
        }
    }
    private func picker() {
        var config = PHPickerConfiguration(photoLibrary:.shared())
        config.filter = .images
        config.selectionLimit = 50
        config.preferredAssetRepresentationMode = .current
        let p = PHPickerViewController(configuration:config)
        p.delegate = self
        host?.present(p,animated:true)
    }
    private func files() {
        let p = UIDocumentPickerViewController(forOpeningContentTypes:[.rawImage,UTType(filenameExtension:"dng") ?? .rawImage],asCopy:true)
        p.allowsMultipleSelection = true
        p.delegate = self
        host?.present(p,animated:true)
    }
    func documentPicker(_ controller: UIDocumentPickerViewController,didPickDocumentsAt urls:[URL]) {
        guard !urls.isEmpty else {return}
        process(urls) { url in try await Task.detached {try Album.store(url)}.value }
    }
    func picker(_ picker:PHPickerViewController,didFinishPicking results:[PHPickerResult]) {
        picker.dismiss(animated:true) {
            guard !results.isEmpty else {return}
            self.process(results) { result in
                if let id = result.assetIdentifier,
                   [.limited,.authorized].contains(PHPhotoLibrary.authorizationStatus(for:.readWrite)),
                   let asset = PHAsset.fetchAssets(withLocalIdentifiers:[id],options:nil).firstObject,
                   let raw = Album.resource(in:asset) {
                    return try await Album.copy(raw)
                }
                let provider = result.itemProvider
                let type = provider.registeredTypeIdentifiers.first {UTType($0)?.conforms(to:.rawImage) == true} ?? UTType.image.identifier
                return try await withCheckedThrowingContinuation { reply in
                    provider.loadFileRepresentation(forTypeIdentifier:type) { url,error in
                        guard let url else {reply.resume(throwing:error ?? Album.Failure.noData); return}
                        reply.resume(with:Result {try Album.store(url)})
                    }
                }
            }
        }
    }
    private func add(_ resources:[PHAssetResource]) {
        process(resources) { try await Album.copy($0) }
    }
    private func process<T>(_ items:[T],_ operation:@escaping (T) async throws -> Bool) {
        guard !working else {return}
        busy(true)
        Task {
            var count = 0, duplicates = 0, failures = 0
            var reason = ""
            for item in items {
                do {
                    if try await operation(item) {count += 1} else {duplicates += 1}
                } catch {failures += 1;reason = error.localizedDescription}
            }
            busy(false)
            var lines = [String]()
            if count > 0 {
                lines.append("Откройте галерею yCam. Если снимок ещё не виден, перезапустите приложение.")
            }
            if duplicates > 0 {lines.append("Уже добавлено ранее: \(duplicates).")}
            if failures > 0 {lines.append("Пропущено: \(failures). "+reason)}
            notice("Добавлено DNG · \(count)",lines.joined(separator:"\n"))
        }
    }
    private func notice(_ title:String,_ message:String) {
        let c = UIAlertController(title:title,message:message,preferredStyle:.alert)
        c.addAction(UIAlertAction(title:"OK",style:.default))
        host?.present(c,animated:true)
    }
}
