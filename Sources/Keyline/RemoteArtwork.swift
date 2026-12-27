import SwiftUI

/// One set of vector geometry drives the illustration, hit regions and SVG export.
/// Coordinates are device-local; scheme bindings never change the physical layout.
struct RemoteArtwork {
    struct Key: Identifiable {
        let id: String
        let center: CGPoint
        let outline: CGPath
        let glyph: CGPath
        let left: Bool
        let row: Int
    }

    static let size = CGSize(width: 220, height: 660)
    let keys: [Key]
    let body: CGPath

    private static let google = RemoteArtwork(remote: .chromecast)
    static func layout(for remote: SupportedRemoteID) -> RemoteArtwork {
        google
    }

    private init(remote: SupportedRemoteID) {
        body = CGPath(roundedRect: CGRect(x: 12, y: 6, width: 194, height: 648),
                      cornerWidth: 92, cornerHeight: 92, transform: nil)
        let ring = CGPoint(x: 110, y: 102)
        let outer: CGFloat = 79
        let inner: CGFloat = 41
        let definitions: [(String, CGFloat, CGFloat, Bool, Int)] = [
            ("03",0.5,0.060,true,0), ("04",0.5,0.245,true,3),
            ("05",0.21,0.154,true,1), ("06",0.79,0.154,false,0),
            ("0B",0.30,0.349,true,4), ("voice",0.70,0.349,false,3),
            ("0A",0.30,0.472,true,5), ("08",0.70,0.472,false,4),
            ("0E",0.30,0.594,true,6), ("0F",0.70,0.594,false,5),
            ("01",0.29,0.717,true,7), ("11",0.70,0.717,false,6),
            ("0C",0.967,0.29,false,1), ("0D",0.967,0.34,false,2),
            ("07",0.5,0.154,true,2)
        ]
        let directions = ["03", "06", "04", "05"]
        keys = definitions.map { id, x, y, left, row in
            let center = CGPoint(x: x * Self.size.width, y: y * Self.size.height)
            let outline: CGPath
            if let direction = directions.firstIndex(of: id) {
                outline = Self.sector(center: ring, outer: outer, inner: inner,
                                      angle: CGFloat(direction) * .pi / 2 - .pi / 2)
            } else {
                let side = ["0C", "0D"].contains(id)
                let radius: CGFloat = 27
                let rect = CGRect(x: center.x - (side ? 6 : radius), y: center.y - (side ? 14 : radius),
                                  width: side ? 12 : radius * 2, height: side ? 28 : radius * 2)
                outline = CGPath(roundedRect: rect, cornerWidth: side ? 5 : radius,
                                 cornerHeight: side ? 5 : radius, transform: nil)
            }
            let symbol = RemoteProfiles.button(id: id, for: remote)!.symbol
            return Key(id: id, center: center, outline: outline,
                       glyph: Self.glyph(symbol, at: center, small: ["0C", "0D"].contains(id)),
                       left: left, row: row)
        }
    }

    private static func sector(center: CGPoint, outer: CGFloat, inner: CGFloat, angle: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let start = angle - .pi / 4 + 0.025, end = angle + .pi / 4 - 0.025
        path.addArc(center: center, radius: outer, startAngle: start, endAngle: end, clockwise: false)
        path.addArc(center: center, radius: inner, startAngle: end, endAngle: start, clockwise: true)
        path.closeSubpath()
        return path
    }

    /// Simple original line glyphs, not raster textures or exported platform font outlines.
    private static func glyph(_ symbol: String, at center: CGPoint, small: Bool) -> CGPath {
        let p = CGMutablePath()
        func line(_ points: [CGPoint]) { p.addLines(between: points) }
        func stroke(_ values: [(CGFloat, CGFloat)]) { line(values.map { CGPoint(x: $0.0, y: $0.1) }) }
        switch symbol {
        case "arrow.up", "arrow.up.to.line": stroke([(5,14),(12,7),(19,14)])
        case "arrow.down", "arrow.down.to.line": stroke([(5,10),(12,17),(19,10)])
        case "arrow.left", "chevron.backward": stroke([(15,5),(8,12),(15,19)])
        case "arrow.right": stroke([(9,5),(16,12),(9,19)])
        case "circle.inset.filled": p.addEllipse(in: CGRect(x: 9, y: 9, width: 6, height: 6))
        case "mic":
            p.addRoundedRect(in: CGRect(x: 9, y: 3, width: 6, height: 12), cornerWidth: 3, cornerHeight: 3)
            stroke([(6,11),(6,13),(8,17),(12,19),(16,17),(18,13),(18,11)])
            stroke([(12,19),(12,22)]); stroke([(8,22),(16,22)])
        case "power":
            p.addArc(center: CGPoint(x: 12,y: 13), radius: 8, startAngle: -.pi / 3,
                     endAngle: .pi * 4 / 3, clockwise: false)
            stroke([(12,2),(12,12)])
        case "house": stroke([(3,11),(12,3),(21,11),(19,11),(19,21),(14,21),(14,14),(10,14),(10,21),(5,21),(5,11),(3,11)])
        case "speaker.plus", "speaker.minus":
            stroke([(5,12),(19,12)])
            if symbol == "speaker.plus" { stroke([(12,5),(12,19)]) }
        case "speaker.slash":
            stroke([(3,9),(7,9),(13,4),(13,20),(7,15),(3,15),(3,9)])
            stroke([(17,9),(23,15)]); stroke([(17,15),(23,9)])
        case "play.rectangle":
            p.addRoundedRect(in: CGRect(x: 2,y: 5,width: 20,height: 14), cornerWidth: 4,cornerHeight: 4)
            stroke([(10,8),(16,12),(10,16),(10,8)])
        case "n.square": stroke([(6,20),(6,4),(18,20),(18,4)])
        case "rectangle.on.rectangle":
            p.addRect(CGRect(x: 3,y: 7,width: 14,height: 14)); stroke([(7,3),(21,3),(21,17)])
        case "magnifyingglass":
            p.addEllipse(in: CGRect(x: 3,y: 3,width: 13,height: 13)); stroke([(15,15),(22,22)])
        case "line.3.horizontal":
            for y: CGFloat in [6,12,18] { stroke([(4,y),(20,y)]) }
        case "delete.left":
            stroke([(9,5),(22,5),(22,19),(9,19),(2,12),(9,5)])
            stroke([(12,9),(18,15)]); stroke([(12,15),(18,9)])
        default: stroke([(6,3),(6,20),(11,15),(15,22),(18,20),(14,13),(21,13),(6,3)])
        }
        let scale: CGFloat = small ? 0.40 : 0.82
        var transform = CGAffineTransform(translationX: center.x - 12 * scale, y: center.y - 12 * scale)
            .scaledBy(x: scale, y: scale)
        return p.copy(using: &transform)!
    }

    func svg() -> String {
        var result = """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 220 660" role="img" aria-label="Keyline remote">
        <style>.body{fill:#f4f4f5;stroke:#b8bcc2}.key{fill:#e4e6e9;stroke:#b8bcc2}.glyph{fill:none;stroke:#424750;stroke-width:1.6;stroke-linecap:round;stroke-linejoin:round;pointer-events:none}.key{transition:stroke .14s,filter .14s}.is-pressed .key{stroke:#35ca82;stroke-width:2;filter:drop-shadow(0 0 4px #35ca82)}@media(prefers-color-scheme:dark){.body{fill:#292c31;stroke:#60656c}.key{fill:#383c43;stroke:#737981}.glyph{stroke:#eceef1}}</style>
        <path class="body" d="\(Self.svgPath(body))"/>
        """
        for key in keys {
            result += #"<g data-button="\#(key.id)"><path class="key" d="\#(Self.svgPath(key.outline))"/><path class="glyph" d="\#(Self.svgPath(key.glyph))"/></g>"# + "\n"
        }
        return result + "</svg>\n"
    }

    private static func svgPath(_ path: CGPath) -> String {
        var commands = [String]()
        func point(_ p: CGPoint) -> String { String(format: "%.3f %.3f", locale: Locale(identifier: "en_US_POSIX"), Double(p.x), Double(p.y)) }
        path.applyWithBlock { element in
            let e = element.pointee
            switch e.type {
            case .moveToPoint: commands.append("M" + point(e.points[0]))
            case .addLineToPoint: commands.append("L" + point(e.points[0]))
            case .addQuadCurveToPoint: commands.append("Q" + point(e.points[0]) + " " + point(e.points[1]))
            case .addCurveToPoint: commands.append("C" + (0..<3).map { point(e.points[$0]) }.joined(separator: " "))
            case .closeSubpath: commands.append("Z")
            @unknown default: break
            }
        }
        return commands.joined(separator: " ")
    }
}

private struct ArtworkKeyShape: Shape {
    let outline: Path
    func path(in rect: CGRect) -> Path {
        outline.applying(CGAffineTransform(scaleX: rect.width / RemoteArtwork.size.width,
                                                y: rect.height / RemoteArtwork.size.height))
    }
}

struct RemoteArtworkView: View {
    let remote: SupportedRemoteID
    var pressedButtons: Set<String> = []
    var selectedButton: String? = nil
    var onSelect: ((String) -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geometry in
            let artwork = RemoteArtwork.layout(for: remote)
            let scale = min(geometry.size.width / RemoteArtwork.size.width, geometry.size.height / RemoteArtwork.size.height)
            illustration(artwork)
                .scaleEffect(scale)
                .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
        }
    }

    private func illustration(_ artwork: RemoteArtwork) -> some View {
        ZStack {
            Path(artwork.body).fill(Color(nsColor: colorScheme == .dark ? .darkGray : .init(white: 0.96, alpha: 1)))
            Path(artwork.body).stroke(Color.primary.opacity(0.22), lineWidth: 0.8)
            ForEach(artwork.keys) { key in
                let pressed = pressedButtons.contains(remote.rawValue + "." + key.id)
                let selected = selectedButton == key.id
                let edge = pressed ? Color.green : selected ? Color.accentColor : Color.primary.opacity(0.18)
                let shape = Path(key.outline)
                shape.fill(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.065))
                shape.stroke(edge, lineWidth: pressed ? 2 : selected ? 1.5 : 0.8)
                    .shadow(color: pressed ? .green.opacity(0.8) : .clear, radius: 5)
                    .animation(.easeOut(duration: pressed ? 0.09 : 0.24), value: pressed)
                Path(key.glyph).stroke(Color.primary.opacity(0.75), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
            }
        }
        .frame(width: RemoteArtwork.size.width, height: RemoteArtwork.size.height)
        .overlay {
            if let onSelect {
                ForEach(artwork.keys) { key in
                    let title = L10n.key(RemoteProfiles.button(id: key.id, for: remote)!.workspaceTitle)
                    Button { onSelect(key.id) } label: {
                        ArtworkKeyShape(outline: Path(key.outline)).fill(.clear)
                            .contentShape(ArtworkKeyShape(outline: Path(key.outline)))
                    }.buttonStyle(.plain)
                        .accessibilityLabel(title)
                        .help(title)
                }
            }
        }
        .accessibilityElement(children: onSelect == nil ? .ignore : .contain)
        .accessibilityLabel(remote.title)
    }
}
