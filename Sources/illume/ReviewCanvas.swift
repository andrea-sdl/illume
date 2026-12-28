import SwiftUI
import AVKit

struct NoteStroke: Codable, Equatable {
    private(set) var points: [CGPoint] = []

    mutating func append(_ location: CGPoint, in video: CGRect) {
        guard video.width > 0, video.height > 0 else { return }
        if points.isEmpty && !video.contains(location) { return }
        let x = min(1, max(0, (location.x - video.minX) / video.width))
        let y = min(1, max(0, (location.y - video.minY) / video.height))
        if let last = points.last, hypot((last.x - x) * video.width, (last.y - y) * video.height) < 1 {
            return
        }
        points.append(CGPoint(x: x, y: y))
    }

    func draw(in video: CGRect, path: inout Path) {
        var started = false
        for point in points where (0...1).contains(point.x) && (0...1).contains(point.y) {
            let location = CGPoint(x: video.minX + point.x * video.width, y: video.minY + point.y * video.height)
            if started { path.addLine(to: location) }
            else {
                path.move(to: location)
                started = true
            }
        }
    }
}

extension [NoteStroke] {
    /// The area covered by a drawing, or nil without one.
    var bounds: CGRect? {
        let points = flatMap(\.points)
        guard let left = points.map(\.x).min(), let right = points.map(\.x).max(),
              let top = points.map(\.y).min(), let bottom = points.map(\.y).max() else { return nil }
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }
}

struct ReviewCanvas: View {
    @ObservedObject var session: Session
    @State private var drawing = NoteStroke()

    var body: some View {
        GeometryReader { geometry in
            let video = AVMakeRect(aspectRatio: session.presentationSize,
                                   insideRect: CGRect(origin: .zero, size: geometry.size))
            if session.point != nil {
                Color.clear.contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 1)
                        .onChanged { value in
                            guard video.contains(value.startLocation) else { return }
                            if drawing.points.isEmpty { drawing.append(value.startLocation, in: video) }
                            drawing.append(value.location, in: video)
                        }
                        .onEnded { value in
                            defer { drawing = NoteStroke() }
                            guard video.contains(value.startLocation) else { return }
                            if drawing.points.isEmpty { drawing.append(value.startLocation, in: video) }
                            drawing.append(value.location, in: video)
                            if drawing.points.count > 1 { session.strokes.append(drawing) }
                        })
                    .onDisappear { drawing = NoteStroke() }
                StrokeMarks(strokes: session.strokes, video: video)
                StrokeMarks(strokes: [drawing], video: video)
            } else {
                Color.clear.contentShape(Rectangle()).onTapGesture { session.togglePlayback() }
                if !session.running {
                    SavedDrawings(playhead: session.playhead, notes: session.notes, video: video)
                }
            }
        }
    }
}

private struct SavedDrawings: View {
    @ObservedObject var playhead: Playhead
    let notes: [Note]
    let video: CGRect

    var body: some View {
        ForEach(notes) { note in
            if let strokes = note.strokes, abs(playhead.time - (note.drawingTime ?? note.time)) < 0.1 {
                StrokeMarks(strokes: strokes, video: video)
            }
        }
    }
}

private struct StrokeMarks: View {
    let strokes: [NoteStroke]
    let video: CGRect

    var body: some View {
        Path { path in
            for stroke in strokes { stroke.draw(in: video, path: &path) }
        }.stroke(.yellow, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
            .shadow(color: .black, radius: 2).allowsHitTesting(false)
    }
}
