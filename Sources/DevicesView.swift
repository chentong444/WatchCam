import CoreImage
import Network
import SwiftUI
import UIKit
import WebKit

struct WatchTarget: Identifiable {
    let id = UUID()
    let name: String
    let url: URL
}

struct DevicesView: View {
    @EnvironmentObject private var server: CameraServer
    @EnvironmentObject private var browser: DeviceBrowser
    @EnvironmentObject private var dimmer: ScreenDimmer
    @State private var watching: WatchTarget?
    @State private var alertText: String?
    @State private var copied = false
    @State private var showRecordings = false

    var body: some View {
        ZStack {
            Color.wcBg.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    PageHeader(eyebrow: "守望 Cam", title: "我的设备") {
                        Button {
                            browser.start()
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(Color.wcText)
                                .frame(width: 44, height: 44)
                                .background(Color.wcSurface)
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .stroke(Color.wcLine, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                    }

                    heroCard

                    if server.isMonitoring {
                        webAccessCard
                    }

                    if server.isMonitoring || server.recording || !server.recordings.isEmpty {
                        recordingsCard
                    }

                    HStack {
                        Text("附近设备")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.wcText)
                        Spacer()
                        Text(browser.devices.isEmpty ? "正在搜索…" : "发现 \(browser.devices.count) 台")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color.wcText3)
                    }
                    .padding(.top, 8)

                    if browser.devices.isEmpty {
                        nearbyEmpty
                    } else {
                        ForEach(browser.devices) { device in
                            deviceRow(device)
                        }
                    }

                    tipCard
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
        }
        .sheet(item: $watching) { target in
            WatchPlayerView(deviceName: target.name, url: target.url)
        }
        .sheet(isPresented: $showRecordings) {
            RecordingsView()
                .environmentObject(server)
        }
        .alert(
            "无法连接",
            isPresented: Binding(
                get: { alertText != nil },
                set: { if !$0 { alertText = nil } }
            )
        ) {
            Button("好", role: .cancel) { alertText = nil }
        } message: {
            Text(alertText ?? "")
        }
    }

    // MARK: - 本机卡片

    @ViewBuilder
    private var heroCard: some View {
        switch server.state {
        case .idle:
            idleHero
        case .standby:
            standbyHero
        case .running:
            runningHero
        case .denied:
            heroShell {
                VStack(alignment: .leading, spacing: 10) {
                    Text("需要相机权限")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("请到「设置 > 守望 Cam」中允许使用相机，才能把这台手机当作摄像头。")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white.opacity(0.62))
                        .fixedSize(horizontal: false, vertical: true)
                    accentButton("打开设置") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .failed(let message):
            heroShell {
                VStack(alignment: .leading, spacing: 10) {
                    Text("摄像头启动失败")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(message)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white.opacity(0.62))
                        .fixedSize(horizontal: false, vertical: true)
                    accentButton("重试") {
                        server.start()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var idleHero: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Circle().fill(Color.wcLive).frame(width: 7, height: 7)
                Text("这台 iPhone · 可立即使用")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.78))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.08))
            .clipShape(Capsule())

            Text("把它放在窗边，\n开始守护家里")
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(.white)
                .lineSpacing(4)
                .padding(.top, 14)

            Text("按需开启摄像头 · 局域网直连 · 画面不经过云端")
                .font(.system(size: 12.5))
                .foregroundStyle(.white.opacity(0.6))
                .padding(.top, 6)

            Button {
                server.start()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "video.fill")
                        .font(.system(size: 15, weight: .semibold))
                    Text("开始监控")
                        .font(.system(size: 15, weight: .bold))
                }
                .foregroundStyle(Color(hex: 0x04211E))
                .frame(height: 48)
                .padding(.horizontal, 20)
                .background(Color.wcAccent)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(.top, 18)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous).fill(Color.wcHero)
        )
    }

    private var standbyHero: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Circle().fill(Color.wcLive).frame(width: 7, height: 7)
                Text(server.clients > 0 ? "已连接 \(server.clients) 台 · 摄像头已关闭" : "待机中 · 相机未开启")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.78))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.08))
            .clipShape(Capsule())

            Text(server.clients > 0 ? "观看端关闭了摄像头" : "有人观看时，\n才打开摄像头")
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(.white)
                .lineSpacing(4)
                .padding(.top, 14)

            Text(server.clients > 0
                 ? "在观看端重新打开摄像头即可恢复画面。"
                 : "平时相机保持休眠，省电、不发热；观看端连上后自动开启，全部离开后自动关闭。")
                .font(.system(size: 12.5))
                .foregroundStyle(.white.opacity(0.6))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)

            HStack(spacing: 8) {
                if let started = server.startedAt {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text("已待机 \(Self.elapsed(from: started, to: context.date))")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
                Spacer(minLength: 8)
                sleepButton(dark: true)
                Button {
                    server.stop()
                } label: {
                    Text("结束监控")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(height: 44)
                        .padding(.horizontal, 18)
                        .background(Color.wcRec)
                        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 18)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous).fill(Color.wcHero)
        )
    }

    private var runningHero: some View {
        VStack(spacing: 0) {
            ZStack {
                Group {
                    if server.cameraOn {
                        CameraPreview(session: server.session)
                    } else {
                        cameraOffPlaceholder
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 210)
                .clipped()

                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        captureBadge
                        if server.recording {
                            recordingBadge
                        }
                        Spacer()
                        Text(server.cameraOn
                             ? "\(server.clients) 台观看 · \(server.fps) fps"
                             : "\(server.clients) 台观看 · 相机已关")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(Color.black.opacity(0.55))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    Spacer()
                    if server.cameraOn {
                        HStack {
                            HStack(spacing: 6) {
                                Text(server.usingFront ? "前置" : "后置")
                                Text(String(format: "%.1f×", Double(server.zoom)))
                                if server.micOn {
                                    Text("麦克风")
                                }
                            }
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(Color.black.opacity(0.55))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            Spacer()
                        }
                    }
                }
                .padding(10)
            }
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(Color.wcLine, lineWidth: 1)
            )

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(server.recording ? "正在监控 · 录像中" : (server.cameraOn ? "正在监控中" : (server.micOn ? "麦克风监听中" : "摄像头已关闭")))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.wcText)
                    Text(server.recording ? "录像保存在本机 · 可回看或分享" : "局域网网页可观看")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color.wcText3)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                sleepButton(dark: false)
                Button {
                    server.stop()
                } label: {
                    Text("结束监控")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(height: 44)
                        .padding(.horizontal, 16)
                        .background(Color.wcRec)
                        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 14)
        }
    }

    private var cameraOffPlaceholder: some View {
        ZStack {
            Color(hex: 0x0B1016)
            VStack(spacing: 8) {
                Image(systemName: server.micOn ? "mic.fill" : "video.slash.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.6))
                Text(server.micOn ? "麦克风监听中 · 摄像头已关闭" : "摄像头已关闭")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                Text("由观看端控制 · 省电中")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.5))
            }
        }
    }

    private var captureBadge: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(server.cameraOn ? Color.wcLive : Color.wcAccent)
                .frame(width: 7, height: 7)
            Text(server.cameraOn ? "LIVE" : (server.micOn ? "MIC" : "IDLE"))
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
            if let started = server.captureStartedAt {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(Self.elapsed(from: started, to: context.date))
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white)
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.55))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var recordingBadge: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(Color.white)
                .frame(width: 6, height: 6)
            Text("REC")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
            if let started = server.recordingStartedAt {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(Self.elapsed(from: started, to: context.date))
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white)
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(Color.wcRec.opacity(0.88))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - 录像

    private var recordingsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "record.circle")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.wcRec)
                Text("录像")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.wcText)
                Spacer()
                if !server.recordings.isEmpty {
                    Button {
                        showRecordings = true
                    } label: {
                        HStack(spacing: 3) {
                            Text("全部 \(server.recordings.count) 个")
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .bold))
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.wcAccentInk)
                    }
                    .buttonStyle(.plain)
                }
            }

            if server.recording {
                HStack(spacing: 10) {
                    Circle()
                        .fill(Color.wcRec)
                        .frame(width: 8, height: 8)
                    Text("正在录像")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Color.wcText)
                    if let started = server.recordingStartedAt {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            Text(Self.elapsed(from: started, to: context.date))
                                .font(.system(size: 12, weight: .medium, design: .monospaced))
                                .foregroundStyle(Color.wcText2)
                        }
                    }
                    Spacer(minLength: 6)
                    Button {
                        server.stopRecording()
                    } label: {
                        Text("停止")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(height: 34)
                            .padding(.horizontal, 14)
                            .background(Color.wcRec)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(12)
                .background(Color.wcRec.opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }

            if let latest = server.recordings.first {
                Button {
                    showRecordings = true
                } label: {
                    HStack(spacing: 10) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.wcSurface2)
                            Image(systemName: "film")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Color.wcAccentInk)
                        }
                        .frame(width: 42, height: 42)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(latest.displayName)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(Color.wcText)
                            Text("\(latest.durationText) · \(latest.sizeText)")
                                .font(.system(size: 11.5))
                                .foregroundStyle(Color.wcText3)
                        }
                        Spacer(minLength: 6)
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 24))
                            .foregroundStyle(Color.wcAccentInk)
                    }
                    .padding(10)
                    .background(Color.wcSurface2.opacity(0.6))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
            } else if !server.recording {
                Text(server.isMonitoring
                     ? "在网页端点击「开始录像」，视频会保存在手机里，可随时回看或分享。"
                     : "开始监控后，可在网页端点击「开始录像」。")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.wcText2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .wcCard(radius: 20)
    }

    // MARK: - 局域网网页访问

    private var accessURL: String? {
        guard let ip = server.localIP, server.port != 0 else { return nil }
        return "http://\(ip):\(server.port)/"
    }

    private var webAccessCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "globe")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.wcAccentInk)
                Text("局域网网页访问")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.wcText)
                Spacer()
                Text("无需装 App")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.wcText3)
            }

            if let url = accessURL {
                HStack(alignment: .top, spacing: 14) {
                    QRCodeView(text: url)
                        .frame(width: 92, height: 92)
                        .padding(8)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                    VStack(alignment: .leading, spacing: 8) {
                        Text(url)
                            .font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Color.wcText)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                        Text("同一 Wi-Fi 下的电脑或手机，用浏览器打开这个地址，或扫左侧二维码，就能看实时画面，并可切换前后镜头、变焦、开关摄像头与麦克风，以及开始/结束录像。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color.wcText2)
                            .fixedSize(horizontal: false, vertical: true)
                        Button {
                            UIPasteboard.general.string = url
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                                copied = false
                            }
                        } label: {
                            Text(copied ? "已复制" : "复制地址")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color.wcAccentInk)
                                .frame(height: 32)
                                .padding(.horizontal, 12)
                                .background(Color.wcAccentSoft)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else {
                HStack(spacing: 10) {
                    ProgressView().tint(Color.wcAccent)
                    Text("正在获取局域网地址…")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color.wcText2)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .wcCard(radius: 20)
    }

    private var nearbyEmpty: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ProgressView().tint(Color.wcAccent)
                Text("正在寻找附近的设备")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.wcText)
            }
            Text("在另一台手机上打开守望 Cam，点「开始监控」，并确保两台手机连接同一个 Wi-Fi。")
                .font(.system(size: 12.5))
                .foregroundStyle(Color.wcText2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .wcCard(radius: 20)
    }

    private var tipCard: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock.shield")
                .font(.system(size: 16))
                .foregroundStyle(Color.wcAccentInk)
            Text("画面只在局域网内直连，不经过云端。旧手机接上电源、保持 App 在前台即可持续工作。")
                .font(.system(size: 12))
                .foregroundStyle(Color.wcText2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.wcAccentSoft)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.top, 4)
    }

    // MARK: - 通用部件

    /// 息屏按钮：深色卡片上用半透明白底，浅色页面上用白底描边。
    private func sleepButton(dark: Bool) -> some View {
        Button {
            dimmer.sleep()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "moon.fill")
                    .font(.system(size: 12, weight: .semibold))
                Text("息屏")
                    .font(.system(size: 14, weight: .bold))
            }
            .foregroundStyle(dark ? Color.white : Color.wcText)
            .frame(height: 44)
            .padding(.horizontal, 14)
            .background(dark ? AnyShapeStyle(Color.white.opacity(0.12)) : AnyShapeStyle(Color.wcSurface))
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(dark ? Color.white.opacity(0.14) : Color.wcLine, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func heroShell<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 24, style: .continuous).fill(Color.wcHero)
            content().padding(20)
        }
    }

    private func accentButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(Color(hex: 0x04211E))
                .frame(height: 44)
                .padding(.horizontal, 18)
                .background(Color.wcAccent)
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func deviceRow(_ device: FoundDevice) -> some View {
        Button {
            open(device)
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color(hex: 0x0D1218))
                    Image(systemName: "video.fill")
                        .foregroundStyle(Color.wcAccent)
                }
                .frame(width: 64, height: 52)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(device.name)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Color.wcText)
                            .lineLimit(1)
                        Circle().fill(Color.wcLive).frame(width: 7, height: 7)
                    }
                    Text("在线 · 局域网直连")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.wcText2)
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.wcText3)
            }
            .padding(10)
            .wcCard(radius: 20)
        }
        .buttonStyle(.plain)
    }

    private func open(_ device: FoundDevice) {
        browser.resolve(device.endpoint) { url in
            if let url = url {
                watching = WatchTarget(name: device.name, url: url)
            } else {
                alertText = "无法解析「\(device.name)」的地址，请确认两台手机在同一个 Wi-Fi 下。"
            }
        }
    }

    static func elapsed(from start: Date, to now: Date) -> String {
        let total = max(0, Int(now.timeIntervalSince(start)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }
}

// MARK: - 全屏观看

struct WatchPlayerView: View {
    let deviceName: String
    let url: URL
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            StreamWebView(url: url).ignoresSafeArea()

            VStack {
                HStack(spacing: 10) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(Color.black.opacity(0.45))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(deviceName)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(.white)
                        HStack(spacing: 5) {
                            Circle().fill(Color(hex: 0x2DD4BF)).frame(width: 6, height: 6)
                            Text("实时画面 · 局域网直连")
                                .font(.system(size: 11))
                                .foregroundStyle(.white.opacity(0.68))
                        }
                    }
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)

                Spacer()
            }
        }
        .preferredColorScheme(.dark)
    }
}

struct StreamWebView: UIViewRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.backgroundColor = .black
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        if context.coordinator.loaded { return }
        context.coordinator.loaded = true
        let html = """
        <html><head><meta name="viewport" content="width=device-width, initial-scale=1"></head>
        <body style="margin:0;background:#000;height:100vh;display:flex;align-items:center;justify-content:center;overflow:hidden">
        <img src="\(url.absoluteString)" style="width:100%;height:100%;object-fit:contain" />
        </body></html>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }

    final class Coordinator {
        var loaded = false
    }
}

// MARK: - 二维码

/// 把局域网地址画成二维码，方便另一台手机直接扫码打开网页。
struct QRCodeView: View {
    let text: String

    var body: some View {
        if let image = QRCodeView.make(text) {
            Image(uiImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
        } else {
            Color.clear
        }
    }

    static func make(_ text: String) -> UIImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 6, y: 6))
        guard let cg = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
