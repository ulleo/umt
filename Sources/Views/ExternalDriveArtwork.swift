import SwiftUI

private func panel(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ radius: CGFloat) -> Path {
    Path(roundedRect: CGRect(x: x, y: y, width: width, height: height), cornerRadius: radius)
}

private func rgb(_ value: Int) -> Color {
    Color(red: Double(value >> 16) / 255, green: Double(value >> 8 & 255) / 255, blue: Double(value & 255) / 255)
}

private extension GraphicsContext {
    func shade(_ path: Path, _ colors: [Int], horizontal: Bool = false) {
        let rect = path.boundingRect
        let end = horizontal ? CGPoint(x: rect.maxX, y: rect.minY) : CGPoint(x: rect.midX, y: rect.maxY)
        fill(path, with: .linearGradient(Gradient(colors: colors.map(rgb)), startPoint: rect.origin, endPoint: end))
    }
}

struct EnclosureArtwork: View {
    let ports: Int?

    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 150, y: size.height / 110)
            let shell = Path { path in
                path.move(to: .init(x: 7, y: 20))
                path.addLine(to: .init(x: 29, y: 6))
                path.addQuadCurve(to: .init(x: 34, y: 4), control: .init(x: 31, y: 4))
                path.addLine(to: .init(x: 138, y: 10))
                path.addQuadCurve(to: .init(x: 146, y: 18), control: .init(x: 146, y: 10))
                path.addLine(to: .init(x: 146, y: 79))
                path.addQuadCurve(to: .init(x: 143, y: 85), control: .init(x: 146, y: 83))
                path.addLine(to: .init(x: 121, y: 99))
                path.closeSubpath()
            }
            let silver = Gradient(colors: [0xeef1f4, 0xdbe1e7, 0x8b96a3, 0xaab4c0].map(rgb))
            context.fill(shell, with: .linearGradient(silver, startPoint: .init(x: 109, y: 16),
                                                       endPoint: .init(x: 126, y: 43)))
            context.stroke(shell, with: .color(rgb(0x8f9aa7)), lineWidth: 0.8)
            for x in stride(from: CGFloat(134), through: 143, by: 3) {
                context.fill(panel(x, 64 - (x - 134) * 0.64, 1.5, 18, 0.75), with: .color(.black.opacity(0.45)))
            }

            context.concatenate(CGAffineTransform(a: 1, b: 0.055, c: 0, d: 1, tx: 4, ty: 18))
            for x: CGFloat in [10, 98] {
                context.fill(panel(x, 72, 12, 8, 1), with: .color(rgb(0x212831)))
            }
            let face = panel(0, 0, 120, 76, 7.5)
            context.shade(face, [0xfdfefe, 0xc9cfd6, 0x89949e])
            context.stroke(face, with: .color(rgb(0x858e9b)), lineWidth: 0.8)
            context.shade(panel(3, 3, 114, 70, 5), [0x0a0d11, 0x191d23])

            // USB port numbers do not identify physical bays. Keep the illustration unlit.
            guard let ports, (1...8).contains(ports) else {
                for y in stride(from: 10, through: 66, by: 4) {
                    context.fill(panel(10, CGFloat(y), 100, 1.5, 0.75), with: .color(rgb(0x49515a)))
                }
                return
            }
            let pitch = 110 / CGFloat(ports)
            let width = min(pitch - 1.5, 27)
            for index in 0..<ports {
                let x = 5 + pitch * (CGFloat(index) + 0.5) - width / 2
                context.shade(panel(x, 5.5, width, 65, 2), [0x575f69, 0x343b44, 0x23282e])
                context.fill(panel(x + 2, 15, width - 4, 46, 2), with: .color(rgb(0x080b10)))
                context.shade(panel(x + 3, 16, width - 7, 44, 1.5), [0x8b929a, 0x565d67, 0x30353b], horizontal: true)
                context.fill(panel(x + 3, 65, width - 6, 2, 1), with: .color(.black.opacity(0.7)))
            }
        }
        .frame(width: 74, height: 54)
        .shadow(color: .black.opacity(0.22), radius: 1.5, y: 2)
        .accessibilityHidden(true)
    }
}

struct PortArtwork: View {
    let connected: Bool
    let warning: Bool

    var body: some View {
        Canvas { context, _ in
            let tray = panel(1, 1, 45, 69, 5)
            context.shade(tray, [0x595e64, 0x373c43, 0x343941, 0x21262a], horizontal: true)
            context.stroke(tray, with: .color(rgb(0x23262b)), lineWidth: 2)
            let grip = panel(7, 18, 33, 46, 3)
            context.shade(grip, [0x575c65, 0x414650, 0x383e47, 0x2e333c])
            context.stroke(grip, with: .color(rgb(0x1e222a)), lineWidth: 1)
            context.fill(panel(9, 18.5, 29, 0.5, 0), with: .color(.white.opacity(0.55)))
            context.fill(panel(7, 54, 33, 5, 0), with: .color(rgb(0x1c2026)))
            context.fill(panel(8, 59, 31, 1, 0), with: .color(.white.opacity(0.2)))
            for row in 0..<4 {
                for column in 0..<5 {
                    let hole = CGRect(x: 12 + 5 * column, y: 29 + 5 * row, width: 3, height: 3)
                    context.fill(Path(ellipseIn: hole), with: .color(rgb(0x171b22)))
                }
            }
            let led = panel(17, 8, 13, 3, 1.5)
            let light = rgb(warning ? 0xffbc4e : 0x60eec1)
            if connected {
                context.addFilter(.shadow(color: light.opacity(0.55), radius: 3))
            }
            context.fill(led, with: .color(connected ? light : rgb(0x181c24)))
        }
        .frame(width: 47, height: 71)
        .shadow(color: .black.opacity(connected ? 0.2 : 0), radius: 2, y: 2)
        .saturation(connected ? 1 : 0)
        .opacity(connected ? 1 : 0.32)
        .accessibilityHidden(true)
    }
}

struct PortableArtwork: View {
    let solidState: Bool?

    private static let texture = Path { path in
        for row in 0..<29 {
            let start: CGFloat = row.isMultiple(of: 2) ? 12 : 13.8
            for column in 0..<14 {
                let dot = CGRect(x: start + 3.6 * CGFloat(column), y: 8 + 3 * CGFloat(row), width: 1.5, height: 1.5)
                path.addEllipse(in: dot)
            }
        }
    }

    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 74, y: size.height / 104)
            switch solidState {
            case true:
                let rubber = panel(7, 3, 60, 94, 11)
                context.shade(rubber.offsetBy(dx: 0, dy: 3), [0x40454a, 0x0b0e12, 0x292d33], horizontal: true)
                context.shade(rubber, [0x484c51, 0x32363c, 0x20242a])
                context.stroke(rubber, with: .color(rgb(0x555b62)), lineWidth: 1)
                context.fill(Self.texture.offsetBy(dx: 0, dy: 0.5), with: .color(.white.opacity(0.2)))
                context.fill(Self.texture, with: .color(.black.opacity(0.6)))
                let eyelet = Path { path in
                    path.move(to: .init(x: 47, y: 9))
                    path.addLine(to: .init(x: 54, y: 9))
                    path.addQuadCurve(to: .init(x: 60, y: 15), control: .init(x: 60, y: 9))
                    path.addLine(to: .init(x: 60, y: 22))
                    path.addQuadCurve(to: .init(x: 56, y: 24), control: .init(x: 60, y: 26))
                    path.addLine(to: .init(x: 45, y: 13))
                    path.addQuadCurve(to: .init(x: 47, y: 9), control: .init(x: 43, y: 9))
                    path.closeSubpath()
                }
                let orange = Gradient(colors: [0xffb452, 0xff7820, 0xdd3e00].map(rgb))
                context.stroke(eyelet, with: .linearGradient(orange, startPoint: .init(x: 60, y: 7),
                                                            endPoint: .init(x: 45, y: 23)), lineWidth: 7)
                context.blendMode = .destinationOut
                context.fill(eyelet, with: .color(.black))
            case false:
                let face = panel(4, 3, 66, 94, 7)
                context.shade(face.offsetBy(dx: 0, dy: 3), [0x8b939a, 0xe6e9ec, 0x7e8893], horizontal: true)
                context.shade(face, [0xffffff, 0xf6f7f8, 0xd5dbe0])
                context.stroke(face, with: .color(rgb(0xa5aeb7)), lineWidth: 1)
                context.fill(panel(58, 40, 3.5, 3.5, 1.75), with: .color(rgb(0x72c9f8)))
                context.clip(to: panel(5, 4, 64, 92, 6))
                context.clip(to: Path(CGRect(x: 5, y: 50, width: 64, height: 46)))
                for x in stride(from: 5, through: 110, by: 6) {
                    let groove = Path { path in
                        path.move(to: .init(x: x, y: 50))
                        path.addLine(to: .init(x: x - 40, y: 96))
                    }
                    context.stroke(groove, with: .color(rgb(0x9ca6ae).opacity(0.45)), lineWidth: 1.5)
                    context.stroke(groove.offsetBy(dx: 2, dy: 0), with: .color(.white), lineWidth: 1.5)
                }
                context.fill(panel(5, 50, 64, 1, 0), with: .color(rgb(0xa0a9b3)))
            case nil:
                let alloy = panel(4, 3, 66, 97, 7)
                context.shade(alloy, [0x507eb7, 0x3665a3, 0x204886, 0x102952], horizontal: true)
                context.stroke(alloy, with: .color(rgb(0x132648)), lineWidth: 1)
                context.shade(panel(5, 90, 64, 9, 4.5), [0x1d2d44, 0x060c16])
                context.stroke(panel(30, 92.5, 14, 4, 2), with: .color(rgb(0xaab7c3)), lineWidth: 1)
                context.fill(panel(33, 94, 8, 1, 0.5), with: .color(rgb(0x64768b)))
                context.fill(panel(54, 93, 3, 3, 1.5), with: .color(rgb(0xc3faff)))
            }
        }
        .frame(width: 65, height: 88)
        .shadow(color: .black.opacity(0.22), radius: 2, y: 2)
        .accessibilityHidden(true)
    }
}
