import SwiftUI
import UIKit

struct SettingsView: View {
    @EnvironmentObject private var server: CameraServer

    var body: some View {
        ZStack {
            Color.wcBg.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    PageHeader(eyebrow: "设置", title: "本机与隐私")

                    groupTitle("摄像头模式")
                    VStack(spacing: 0) {
                        HStack {
                            Text("视频画质")
                                .font(.system(size: 14.5, weight: .medium))
                                .foregroundStyle(Color.wcText)
                            Spacer()
                            Picker(
                                "视频画质",
                                selection: Binding(
                                    get: { server.quality },
                                    set: { server.setQuality($0) }
                                )
                            ) {
                                Text("720p").tag(0)
                                Text("1080p").tag(1)
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 170)
                        }
                        .padding(14)
                        divider
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("运动侦测")
                                    .font(.system(size: 14.5, weight: .medium))
                                    .foregroundStyle(Color.wcText)
                                Text("画面有明显变化时自动记录事件")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(Color.wcText3)
                            }
                            Spacer()
                            Toggle("", isOn: $server.motionEnabled)
                                .labelsHidden()
                                .tint(Color.wcAccent)
                        }
                        .padding(14)
                        divider
                        infoRow("当前状态", value: statusText)
                    }
                    .wcCard(radius: 20)

                    groupTitle("隐私与安全")
                    VStack(spacing: 0) {
                        settingText("局域网直连", desc: "画面只在本机与观看端之间传输，不经过云端")
                        divider
                        settingText("无需账号", desc: "不需要注册或登录，不收集任何数据")
                        divider
                        settingText("使用提示", desc: "保持 App 在前台并连接电源，避免系统锁定摄像头")
                    }
                    .wcCard(radius: 20)

                    groupTitle("关于")
                    VStack(spacing: 0) {
                        infoRow("应用", value: "守望 Cam")
                        divider
                        infoRow("版本", value: "1.0.1 (2)")
                        divider
                        infoRow("设备名称", value: UIDevice.current.name)
                    }
                    .wcCard(radius: 20)

                    Text("让旧手机继续工作")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.wcText3)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 8)
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
        }
    }

    private var statusText: String {
        switch server.state {
        case .running: return server.cameraOn ? "监控中" : "仅麦克风"
        case .standby: return "待机 · 有人观看才开相机"
        case .denied: return "未授权相机"
        case .failed: return "启动失败"
        case .idle: return "未运行"
        }
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.wcLine)
            .frame(height: 1)
            .padding(.leading, 14)
    }

    private func groupTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(Color.wcText3)
            .padding(.leading, 4)
            .padding(.top, 6)
    }

    private func infoRow(_ title: String, value: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 14.5, weight: .medium))
                .foregroundStyle(Color.wcText)
            Spacer()
            Text(value)
                .font(.system(size: 12.5))
                .foregroundStyle(Color.wcText2)
                .lineLimit(1)
        }
        .padding(14)
    }

    private func settingText(_ title: String, desc: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 14.5, weight: .medium))
                .foregroundStyle(Color.wcText)
            Text(desc)
                .font(.system(size: 11.5))
                .foregroundStyle(Color.wcText3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
    }
}
