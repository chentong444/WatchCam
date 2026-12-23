import SwiftUI
import UIKit

/// 伪息屏：把屏幕亮度降到 0 并盖上纯黑遮罩，App 保持在前台继续监听/采集。
/// 双击屏幕恢复原来的亮度。iOS 不允许 App 主动锁屏（锁屏后会被挂起），
/// 所以用「亮度 0 + 纯黑界面」来达到晚上不发光的效果。
final class ScreenDimmer: ObservableObject {
    @Published private(set) var isOff = false
    @Published private(set) var showHint = false

    private var savedBrightness: CGFloat?
    private var hintWork: DispatchWorkItem?

    func sleep() {
        guard !isOff else { return }
        let screen = UIScreen.main
        savedBrightness = screen.brightness
        screen.brightness = 0
        withAnimation(.easeInOut(duration: 0.22)) {
            isOff = true
            showHint = true
        }
        hintWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            withAnimation(.easeOut(duration: 0.45)) {
                self?.showHint = false
            }
        }
        hintWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: work)
    }

    func wake() {
        guard isOff else { return }
        hintWork?.cancel()
        hintWork = nil
        withAnimation(.easeInOut(duration: 0.22)) {
            isOff = false
            showHint = false
        }
        if let value = savedBrightness {
            UIScreen.main.brightness = value
            savedBrightness = nil
        }
    }
}

/// 息屏遮罩：纯黑全屏，双击唤醒。刚进入的两秒多会显示一行极暗提示，之后完全纯黑。
struct ScreenOffOverlay: View {
    let showHint: Bool
    let onWake: () -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if showHint {
                VStack(spacing: 10) {
                    Image(systemName: "hand.tap")
                        .font(.system(size: 26, weight: .light))
                    Text("双击屏幕点亮")
                        .font(.system(size: 13, weight: .medium))
                }
                .foregroundStyle(Color(white: 0.5))
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            onWake()
        }
    }
}
