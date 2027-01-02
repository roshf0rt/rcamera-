import AVKit
import SwiftUI
import LumaCore

extension View {
    @ViewBuilder
    func remoteCapture(enabled: Bool, handle: @escaping (RemoteButton.Phase) -> Void) -> some View {
        if #available(iOS 18.0, *) {
            self.onCameraCaptureEvent(isEnabled:enabled) { event in
                switch event.phase {
                case .began: handle(.down)
                case .ended: handle(.up)
                case .cancelled: handle(.cancel)
                @unknown default: handle(.cancel)
                }
            }
        } else {
            self
        }
    }
}

struct RemoteControls: View {
    let enabled: Bool
    let change: () -> Void
    var body: some View {
        Section {
            Button(action:change) {
                Label(enabled ? "Выключить режим TEST" : "Снимать кнопкой TEST · LED",
                      systemImage:enabled ? "stop.circle" : "camera.aperture")
            }
            DisclosureGroup("Как настроить A2") {
                Text("1. Подключите A2 в Godox Camera. В настройках откройте Firmware Upgrade и проверьте обе прошивки, Bluetooth и MCU.")
                Text("2. Убедитесь, что кнопка TEST на A2 делает кадр в штатной «Камере» iPhone. Оставьте A2 сопряжённой с iPhone.")
                Text("3. Включите режим TEST в Luma. В видоискателе нажмите физическую кнопку TEST на A2. Экранный спуск снимает без команды вспышке.")
                Text("Для проверки системного спуска можно нажать кнопку громкости iPhone. Она не включает свет A2.")
                Link("Инструкция Godox A2 (PDF)",destination:URL(string:"https://www.godox.com/Downloads/Godox_A2_EN.pdf")!)
                Link("Совместимость по данным Godox",destination:URL(string:"https://www.godox.com/product-e/Smartphone-flash-A2.html")!)
            }.font(.subheadline)
        } header: {
            Text("LED · системный спуск")
        } footer: {
            Text("Экспериментально. Для A2 с поддержкой штатной камеры. TEST использует системную кнопку спуска iOS. Ксенон и TTL доступны в Godox Camera.")
        }
    }
}
