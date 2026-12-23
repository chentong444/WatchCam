import AVFoundation
import SwiftUI

struct RootView: View {
    @StateObject private var server = CameraServer()
    @StateObject private var browser = DeviceBrowser()
    @StateObject private var dimmer = ScreenDimmer()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            TabView {
                DevicesView()
                    .tabItem { Label("设备", systemImage: "video") }
                WatchView()
                    .tabItem { Label("观看", systemImage: "eye") }
                EventsView()
                    .tabItem { Label("事件", systemImage: "bell") }
                SettingsView()
                    .tabItem { Label("设置", systemImage: "slider.horizontal.3") }
            }
            .tint(Color.wcAccentInk)
            .environmentObject(server)
            .environmentObject(browser)
            .environmentObject(dimmer)

            if dimmer.isOff {
                ScreenOffOverlay(showHint: dimmer.showHint) {
                    dimmer.wake()
                }
                .transition(.opacity)
                .zIndex(10)
            }
        }
        .statusBarHidden(dimmer.isOff)
        .persistentSystemOverlays(dimmer.isOff ? .hidden : .automatic)
        .onAppear {
            browser.start()
        }
        .onChange(of: scenePhase) { phase in
            // 切到后台或锁屏时恢复亮度，避免回到桌面时屏幕还是黑的；同时结束录像，保证文件完整
            if phase != .active {
                dimmer.wake()
                if server.recording {
                    server.stopRecording()
                }
            }
        }
        .onChange(of: server.isMonitoring) { monitoring in
            if !monitoring {
                dimmer.wake()
            }
        }
    }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.backgroundColor = .black
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
        }
        if let conn = uiView.previewLayer.connection, conn.isVideoOrientationSupported {
            conn.videoOrientation = .portrait
        }
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
}
