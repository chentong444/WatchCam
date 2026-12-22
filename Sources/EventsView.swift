import SwiftUI
import UIKit

struct EventsView: View {
    @EnvironmentObject private var server: CameraServer

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    var body: some View {
        ZStack {
            Color.wcBg.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    PageHeader(eyebrow: "事件与回放", title: "发生了什么")

                    if server.events.isEmpty {
                        emptyState
                    } else {
                        Text("今天 · 共 \(server.events.count) 条")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color.wcText3)
                            .padding(.top, 4)
                        ForEach(server.events) { event in
                            eventRow(event)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "bell.slash")
                .font(.system(size: 25))
                .foregroundStyle(Color.wcText3)
                .frame(width: 64, height: 64)
                .background(Color.wcSurface)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .stroke(Color.wcLine, lineWidth: 1)
                )
            Text("还没有事件")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.wcText)
            Text("开启监控后，画面有明显变化会自动记录一条事件，\n并附上当时的一张截图。")
                .font(.system(size: 12.5))
                .foregroundStyle(Color.wcText3)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
    }

    private func eventRow(_ event: MotionEvent) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Color(hex: 0x0B1016)
                if let image = event.image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: "video")
                        .foregroundStyle(Color.wcText3)
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("移动侦测")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.wcText)
                    Circle().fill(Color.wcRec).frame(width: 7, height: 7)
                }
                Text("画面有明显变化 · \(UIDevice.current.name)")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.wcText2)
                    .lineLimit(1)
                Text(Self.timeFormatter.string(from: event.date))
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.wcText3)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .wcCard(radius: 18)
    }
}
