import SwiftUI
import UIKit

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: 1.0
        )
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0
        )
    }

    init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { traits in
            UIColor(hex: traits.userInterfaceStyle == .dark ? dark : light)
        })
    }

    // 与 HTML 原型一致的设计 Token
    static let wcBg = Color(light: 0xF4F5F7, dark: 0x0B0D10)
    static let wcSurface = Color(light: 0xFFFFFF, dark: 0x14171C)
    static let wcSurface2 = Color(light: 0xEEF0F3, dark: 0x1C2027)
    static let wcText = Color(light: 0x111418, dark: 0xF2F4F7)
    static let wcText2 = Color(light: 0x5B6470, dark: 0xA3ACB9)
    static let wcText3 = Color(light: 0x8A929E, dark: 0x6E7785)
    static let wcLine = Color.primary.opacity(0.08)
    static let wcAccent = Color(light: 0x0FB5A5, dark: 0x2DD4BF)
    static let wcAccentInk = Color(light: 0x0A7F74, dark: 0x5EEAD4)
    static let wcAccentSoft = Color.wcAccent.opacity(0.12)
    static let wcRec = Color(light: 0xF04438, dark: 0xFF5A4E)
    static let wcLive = Color(light: 0x12B8A6, dark: 0x2DD4BF)
    static let wcHero = LinearGradient(
        colors: [Color(hex: 0x171E26), Color(hex: 0x0D1116), Color(hex: 0x0E2B29)],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

extension View {
    func wcCard(radius: CGFloat = 20) -> some View {
        self
            .background(Color.wcSurface)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .stroke(Color.wcLine, lineWidth: 1)
            )
    }
}

struct PageHeader<Trailing: View>: View {
    let eyebrow: String
    let title: String
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                Text(eyebrow.uppercased())
                    .font(.system(size: 11, weight: .bold))
                    .tracking(1.6)
                    .foregroundStyle(Color.wcText3)
                Text(title)
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(Color.wcText)
            }
            Spacer(minLength: 12)
            trailing()
        }
        .padding(.top, 6)
    }
}

extension PageHeader where Trailing == EmptyView {
    init(eyebrow: String, title: String) {
        self.init(eyebrow: eyebrow, title: title, trailing: { EmptyView() })
    }
}
