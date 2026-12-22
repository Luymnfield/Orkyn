import SwiftUI

/// The whale and the wake are independent of the app icon so they can follow the accent.
struct OrkynWake: View {
    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 140, y: size.height / 74)
            let ink = PelorusTheme.accentText
            var tail = Path()
            tail.move(to: CGPoint(x: 44, y: 58))
            tail.addCurve(to: CGPoint(x: 63, y: 22), control1: CGPoint(x: 45, y: 39), control2: CGPoint(x: 57, y: 32))
            tail.addQuadCurve(to: CGPoint(x: 56, y: 13), control: CGPoint(x: 64, y: 16))
            tail.addQuadCurve(to: CGPoint(x: 78, y: 15), control: CGPoint(x: 67, y: 9))
            tail.addQuadCurve(to: CGPoint(x: 109, y: 20), control: CGPoint(x: 97, y: 10))
            tail.addCurve(to: CGPoint(x: 82, y: 38), control1: CGPoint(x: 103, y: 32), control2: CGPoint(x: 92, y: 34))
            tail.addQuadCurve(to: CGPoint(x: 69, y: 47), control: CGPoint(x: 77, y: 46))
            tail.addQuadCurve(to: CGPoint(x: 71, y: 39), control: CGPoint(x: 72, y: 43))
            tail.addQuadCurve(to: CGPoint(x: 44, y: 58), control: CGPoint(x: 55, y: 40))
            context.fill(tail, with: .linearGradient(Gradient(colors: [ink, PelorusTheme.ink]),
                                                    startPoint: CGPoint(x: 50, y: 25), endPoint: CGPoint(x: 68, y: 53)))
            var belly = Path()
            belly.move(to: CGPoint(x: 48, y: 48))
            belly.addQuadCurve(to: CGPoint(x: 109, y: 20), control: CGPoint(x: 68, y: 15))
            belly.addCurve(to: CGPoint(x: 48, y: 48), control1: CGPoint(x: 91, y: 35), control2: CGPoint(x: 65, y: 25))
            context.fill(belly, with: .color(PelorusTheme.canvas))
            for i in 0..<3 {
                let left = [12.0, 27, 47][i]
                let y = 55.0 + Double(i) * 5
                var ripple = Path()
                ripple.move(to: CGPoint(x: left, y: y))
                ripple.addCurve(to: CGPoint(x: 140-left, y: y), control1: CGPoint(x: 52, y: y-6), control2: CGPoint(x: 80, y: y+6))
                context.stroke(ripple, with: .color(ink.opacity(0.7 - 0.18 * Double(i))), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            }
        }.aspectRatio(140/74, contentMode: .fit).accessibilityHidden(true)
    }
}

struct StudioArtwork: View {
    let icon: String
    let tint: Color
    var body: some View {
        ZStack {
            switch icon {
            case "camera.filters":
                Coastline(hue: OrkynAccent.current.preview)
                Image(systemName: "viewfinder").font(.system(size: 44, weight: .ultraLight))
                    .foregroundStyle(.white).shadow(radius: 3)
            case "film":
                LinearGradient(colors: [.orange, .pink, .indigo], startPoint: .bottomLeading, endPoint: .topTrailing)
                    .overlay {
                        HStack(spacing: 5) {
                        ForEach(0..<5) { index in
                            ZStack {
                                RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.34))
                                Circle().fill(.white.opacity(0.18)).frame(width: 50).offset(x: CGFloat(index-2)*12, y: 22)
                            }.frame(width: 78, height: 54).clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                    .fixedSize().padding(.vertical, 7)
                    .background(.black.opacity(0.28))
                    .rotationEffect(.degrees(-9))
                    }
                Image(systemName: "play.fill").font(.system(size: 21)).foregroundStyle(.white)
            case "music.note":
                LinearGradient(colors: [.indigo, .pink, .orange], startPoint: .topLeading, endPoint: .bottomTrailing)
                HStack(spacing: 4) {
                    ForEach(0..<21) { i in
                        Capsule().fill(.white.opacity(0.75)).frame(width: 3, height: 10 + 42 * abs(sin(Double(i) * 0.71) * cos(Double(i) * 0.23)))
                    }
                }
            default:
                LinearGradient(colors: [tint, .indigo, .purple], startPoint: .bottomLeading, endPoint: .topTrailing)
                Canvas { context, size in
                    for i in 0..<7 {
                        let shift = CGFloat(i) * 13 - 38
                        var ribbon = Path()
                        ribbon.move(to: CGPoint(x: -10, y: size.height + shift))
                        ribbon.addCurve(to: CGPoint(x: size.width+8, y: shift),
                                        control1: CGPoint(x: size.width * 0.28, y: shift - 65),
                                        control2: CGPoint(x: size.width * 0.6, y: size.height + shift + 64))
                        context.stroke(ribbon, with: .linearGradient(Gradient(colors: [.cyan, .white.opacity(0.12), .pink]),
                                                                      startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)), lineWidth: 10)
                    }
                }
                Image(systemName: "paintbrush.pointed.fill").font(.system(size: 32)).foregroundStyle(.white).shadow(radius: 6)
            }
        }
        .frame(maxWidth: .infinity).frame(height: 86)
        .clipped().accessibilityHidden(true)
    }
}
