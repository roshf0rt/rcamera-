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
                Label(enabled ? "Выключить системный спуск" : "Системный спуск · RAW / JPEG",
                      systemImage:enabled ? "stop.circle" : "camera.aperture")
            }
            DisclosureGroup("Как работает системный спуск") {
                Text("iOS должна передать нажатие TEST в Luma. Проверить приём системных нажатий можно кнопкой громкости iPhone. Она сама не включает свет.")
                Text("Если A2 вспыхивает без снимка, выберите «Поймать импульс · JPEG».")
                Link("Инструкция Godox A2 (PDF)",destination:URL(string:"https://www.godox.com/Downloads/Godox_A2_EN.pdf")!)
                Link("Совместимость по данным Godox",destination:URL(string:"https://www.godox.com/product-e/Smartphone-flash-A2.html")!)
            }.font(.subheadline)
        } header: {
            Text("LED · системный спуск")
        } footer: {
            Text("Экспериментально. Экранный спуск работает без команды вспышке. Для TTL используйте Godox Camera.")
        }
    }
}

struct OpticalProgress: View {
    let seconds: Int
    let cancel: () -> Void
    var body: some View {
        VStack(spacing:12) {
            if seconds == 0 {
                Label("Готовлю камеру…",systemImage:"hourglass")
            } else {
                Label("Нажмите TEST на A2 · \(seconds) с",systemImage:"bolt.fill")
                    .foregroundStyle(.orange).monospacedDigit()
                ProgressView(value:Double(seconds),total:15).tint(.orange).frame(maxWidth:240)
            }
            Button("Отменить",action:cancel)
                .padding(.horizontal,22).frame(minHeight:46)
                .background(.white.opacity(0.12),in:Capsule())
        }.font(.headline).frame(minHeight:140)
    }
}
