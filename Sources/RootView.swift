import AVFoundation
import SwiftUI

struct RootView: View {
    @StateObject private var server = CameraServer()
    @StateObject private var browser = DeviceBrowser()

    var body: some View {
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
        .onAppear {
            browser.start()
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
