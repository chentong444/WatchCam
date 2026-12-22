import SwiftUI

struct WatchView: View {
    @EnvironmentObject private var browser: DeviceBrowser
    @State private var watching: WatchTarget?
    @State private var alertText: String?

    var body: some View {
        ZStack {
            Color.wcBg.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    PageHeader(eyebrow: "实时观看", title: "正在守护") {
                        HStack(spacing: 6) {
                            Circle().fill(Color.wcLive).frame(width: 7, height: 7)
                            Text(browser.devices.isEmpty ? "搜索中" : "\(browser.devices.count) 路在线")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Color.wcText2)
                        }
                        .padding(.horizontal, 11)
                        .frame(height: 30)
                        .background(Color.wcSurface)
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(Color.wcLine, lineWidth: 1))
                    }

                    if browser.devices.isEmpty {
                        emptyCard
                    } else {
                        ForEach(browser.devices) { device in
                            watchCard(device)
                        }
                    }

                    HStack(spacing: 7) {
                        Image(systemName: "lock.shield")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.wcText3)
                        Text("局域网直连 · 不经过云端 · 无需账号")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(Color.wcText3)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 6)
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
        }
        .sheet(item: $watching) { target in
            WatchPlayerView(deviceName: target.name, url: target.url)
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

    private var emptyCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "eye.slash")
                .font(.system(size: 26))
                .foregroundStyle(Color.wcText3)
                .frame(width: 64, height: 64)
                .background(Color.wcSurface)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .stroke(Color.wcLine, lineWidth: 1)
                )
            Text("还没有可观看的设备")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.wcText)
            Text("在另一台手机上打开守望 Cam 并点「开始监控」，\n它就会出现在这里。")
                .font(.system(size: 12.5))
                .foregroundStyle(Color.wcText3)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    private func watchCard(_ device: FoundDevice) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color(hex: 0x0D1218))
                    Image(systemName: "video.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(Color.wcAccent)
                }
                .frame(width: 72, height: 56)

                VStack(alignment: .leading, spacing: 4) {
                    Text(device.name)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.wcText)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        Circle().fill(Color.wcLive).frame(width: 7, height: 7)
                        Text("在线 · 等待观看")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.wcText2)
                    }
                }
                Spacer(minLength: 8)
            }

            Button {
                open(device)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 13, weight: .semibold))
                    Text("全屏观看")
                        .font(.system(size: 14, weight: .bold))
                }
                .foregroundStyle(Color(hex: 0x04211E))
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .background(Color.wcAccent)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .wcCard(radius: 22)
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
}
