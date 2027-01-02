import SwiftUI
import ToolulaCore

/// Drawn on the same grid as the Pod seals, using the current sidebar foreground.
struct TeamMark: View {
    enum Kind { case tasks, automation, team, bot }
    let kind: Kind

    private var strokes: String {
        switch kind {
        case .tasks:
            return "M10 28 L21 39 L40 16 M54 29 L90 29 M10 68 L21 79 L40 56 M54 69 L80 69"
        case .automation:
            return "M80 29 C57 -3 10 14 10 53 C10 96 73 105 88 61 M81 10 L82 31 L61 32 M50 36 L50 54 L64 63"
        case .team:
            return "M8 85 C8 48 62 48 62 85 M35 13 C10 13 10 48 35 48 C60 48 60 13 35 13 Z M69 57 C83 58 92 69 92 83 M76 8 C76 23 84 30 95 30 C83 30 76 37 76 50 C76 37 69 30 57 30 C69 30 76 23 76 8 Z"
        case .bot:
            return "M26 30 L74 30 C94 30 94 82 74 82 L26 82 C6 82 6 30 26 30 Z M50 28 L50 10 M43 10 L57 10 M36 51 L36 60 M64 51 L64 60 M6 52 L6 60 M94 52 L94 60"
        }
    }

    var body: some View {
        SVGShape(data: strokes).stroke(style: StrokeStyle(lineWidth: 1.55, lineCap: .round, lineJoin: .round))
            .accessibilityHidden(true)
    }
}

/// The badge stays stable across launches and locales. Existing Pod members keep their own seals.
enum TeamCreature: CaseIterable {
    case puffer, octopus, seal, courier, crab, jelly

    static func job(_ job: Position) -> Self {
        if job.codes { return .octopus }
        if job.answers { return .seal }
        return .puffer
    }

    static func bot(_ bot: BotRecord) -> Self {
        let role = (bot.role + " " + bot.name).lowercased()
        if ["mail", "邮件", "郵件", "inbox", "correo", "courrier"].contains(where: role.contains) { return .courier }
        if bot.connectors.contains(where: { $0.kind == .github && $0.enabled }) ||
            ["code", "review", "代码", "程式碼", "github", "审查"].contains(where: role.contains) { return .crab }
        return .jelly
    }
}

struct TeamPortrait: View {
    let position: Position
    var size: CGFloat = 62
    var body: some View { CreatureArt(creature: .job(position), size: size) }
}

struct CreatureArt: View {
    let creature: TeamCreature
    let size: CGFloat

    var body: some View {
        Canvas { context, bounds in
            context.scaleBy(x: bounds.width / 100, y: bounds.height / 100)
            let ink = Color(red: 0.10, green: 0.16, blue: 0.26)
            let blush = Color(red: 1, green: 0.46, blue: 0.42)
            let sky = Color(red: 0.27, green: 0.72, blue: 0.98)
            let grape = Color(red: 0.46, green: 0.31, blue: 0.82)
            func path(_ d: String) -> Path { SVGShape(data: d).path(in: CGRect(x: 0, y: 0, width: 100, height: 100)) }
            func oval(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: Color) {
                context.fill(Path(ellipseIn: CGRect(x: x-w/2, y: y-h/2, width: w, height: h)), with: .color(color))
            }
            func line(_ d: String, _ width: CGFloat = 3.5, _ color: Color? = nil) {
                context.stroke(path(d), with: .color(color ?? ink), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
            }
            func fill(_ d: String, _ top: Color, _ bottom: Color? = nil) {
                let p = path(d)
                let rect = p.boundingRect
                let paint = GraphicsContext.Shading.linearGradient(Gradient(colors: [top, bottom ?? top]),
                    startPoint: CGPoint(x: 40, y: rect.minY), endPoint: CGPoint(x: 60, y: rect.maxY))
                context.fill(p, with: paint)
            }
            func eye(_ x: CGFloat, _ y: CGFloat) {
                oval(x, y, 7.5, 10.5, ink)
                oval(x+1.1, y-2, 2.5, 3, .white)
            }
            func cheeks(_ x: CGFloat, _ y: CGFloat) {
                oval(x, y, 11, 6, blush)
                oval(100-x, y, 11, 6, blush)
            }
            func sparkle(_ x: CGFloat, _ y: CGFloat, _ color: Color) {
                var star = context
                star.translateBy(x: x-50, y: y-50)
                star.fill(path("M50 39 C51 46 53 49 59 50 C53 51 51 53 50 61 C49 54 47 51 41 50 C47 49 49 46 50 39 Z"), with: .color(color))
            }
            // Small reflected highlights and an oval shadow keep the silhouettes legible on dark cards.
            oval(50, 90, 62, 7, .gray.opacity(0.18))
            switch creature {
            case .puffer:
                let sun = Color(red: 1, green: 0.80, blue: 0.19)
                let orange = Color(red: 1, green: 0.45, blue: 0.12)
                fill("M19 48 C4 32 0 42 5 54 C-1 67 6 72 22 61 Z", sun, orange)
                fill("M27 33 L23 17 L40 24 L50 7 L60 23 L77 15 L74 33 L92 38 L82 49 L91 66 L74 69 L71 86 L54 79 L40 88 L34 73 L15 74 L22 57 L10 42 Z", sun, orange)
                fill("M16 53 C15 9 84 7 85 51 C88 97 14 99 16 53 Z", sun, orange)
                fill("M20 60 C28 44 69 44 82 59 C78 94 27 94 20 60 Z", .white, Color(red: 1, green: 0.9, blue: 0.72))
                oval(35, 33, 7, 7, orange)
                oval(45, 28, 4, 4, orange)
                eye(42, 48)
                line("M64 49 C66 44 70 44 72 48", 4)
                fill("M51 56 C51 51 57 51 59 54 C67 52 67 62 59 62 C55 65 49 62 51 56 Z", blush, .red)
                oval(35, 57, 10, 6, blush)
                oval(75, 56, 9, 6, blush)
                fill("M28 52 C7 48 10 69 29 64 Z", sun, orange)
                sparkle(89, 20, sun)
                oval(14, 25, 6, 6, sky)
            case .octopus:
                let aqua = Color(red: 0.25, green: 0.88, blue: 0.76)
                let sea = Color(red: 0.01, green: 0.53, blue: 0.56)
                line("M32 63 C32 81 10 87 10 68 M68 63 C68 81 90 87 90 68", 14, sea)
                fill("M19 53 C10 0 91 0 81 53 C77 70 90 82 76 86 C70 89 63 84 62 76 C62 99 38 99 38 76 C34 95 13 87 19 74 C22 66 21 59 19 53 Z", aqua, sea)
                line("M32 27 C35 23 39 22 43 21", 4, .white.opacity(0.73))
                oval(59, 26, 5, 5, sea)
                oval(66, 30, 3, 3, sea)
                for x: CGFloat in [34, 66] {
                    oval(x, 48, 30, 30, ink)
                    oval(x, 48, 22, 22, .white)
                    eye(x, 49)
                }
                line("M46 47 L54 47 M19 45 L14 43 M81 45 L86 43", 4)
                line("M45 62 C47 67 53 67 55 62")
                cheeks(26, 65)
                sparkle(87, 18, .orange)
            case .seal:
                line("M15 52 C11 -1 89 -1 85 52", 7, grape)
                fill("M16 58 C14 1 86 1 84 58 C85 68 93 71 94 80 C95 86 85 88 78 83 C65 94 35 94 22 83 C14 89 5 86 6 80 C7 72 16 68 16 58 Z",
                     Color(red: 0.88, green: 0.85, blue: 1), Color(red: 0.63, green: 0.55, blue: 0.99))
                oval(50, 63, 54, 43, .white)
                eye(34, 48)
                eye(66, 48)
                cheeks(26, 59)
                fill("M44 55 C43 50 57 50 56 55 L50 61 Z", ink)
                line("M50 58 C50 64 44 66 42 62 M50 58 C50 64 56 66 58 62", 2.8)
                line("M14 47 L14 58 M86 47 L86 58", 15, grape)
                line("M14 45 L14 53 M86 45 L86 53", 5, .white.opacity(0.5))
                line("M86 63 C85 72 78 74 66 74", 4)
                oval(64, 74, 13, 9, ink)
                sparkle(17, 15, blush)
            case .courier:
                fill("M31 49 C10 22 -6 33 11 47 C-2 48 5 61 19 64 L34 63 Z M69 49 C90 22 106 33 89 47 C102 48 95 61 81 64 L66 63 Z", .cyan, sky)
                fill("M14 41 L44 15 C48 11 52 11 56 15 L86 41 L86 78 L14 78 Z", .orange, blush)
                fill("M24 59 L24 33 C24 23 76 23 76 33 L76 59 Z", .white, .white)
                eye(37, 39)
                eye(63, 39)
                line("M46 44 C48 48 52 48 54 44", 3)
                fill("M14 41 L50 63 L86 41 L86 75 C86 81 83 84 77 84 L23 84 C17 84 14 81 14 75 Z", .yellow, .orange)
                line("M20 76 L42 60 M80 76 L58 60", 3, .white.opacity(0.75))
                fill("M50 61 C41 52 34 64 50 75 C66 64 59 52 50 61 Z", .pink)
                sparkle(79, 14, .orange)
            case .crab:
                line("M30 70 L22 82 M42 73 L38 87 M70 70 L78 82 M58 73 L62 87 M27 62 L12 47 M73 62 L88 47", 7, .red)
                fill("M18 53 C-2 50 0 25 12 20 L16 34 L26 23 C33 38 30 48 18 53 Z M82 53 C102 50 100 25 88 20 L84 34 L74 23 C67 38 70 48 82 53 Z", .orange, .red)
                oval(39, 38, 17, 22, blush)
                oval(61, 38, 17, 22, blush)
                eye(39, 33)
                eye(61, 33)
                fill("M15 58 C15 32 85 32 85 58 C85 88 15 88 15 58 Z", blush, .red)
                oval(50, 60, 53, 30, ink)
                line("M39 54 L32 60 L39 66 M61 54 L68 60 L61 66 M53 52 L47 68", 4, .cyan)
                sparkle(51, 12, .orange)
            case .jelly:
                line("M29 63 C19 76 39 77 28 84 M50 62 C40 78 60 78 50 88 M71 63 C61 76 81 77 70 84", 8, sky)
                fill("M11 57 C11 -5 89 -5 89 57 C89 70 74 73 69 64 C63 77 37 77 31 64 C26 73 11 70 11 57 Z", .cyan, grape)
                line("M29 30 L36 25", 5, .white.opacity(0.65))
                eye(35, 46)
                eye(65, 46)
                line("M45 53 C47 58 53 58 55 53")
                cheeks(26, 54)
                sparkle(85, 15, sky)
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}
