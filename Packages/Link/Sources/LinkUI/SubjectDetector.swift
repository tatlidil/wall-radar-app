#if os(iOS) || os(macOS) // macOS only so the detector can be tried on still pictures.
import Vision
import CoreVideo
import ImageIO
import RadarKit
import LinkCore

struct SeenSubject: Sendable {
    var subject: Subject
    var confidence: Float
    /// Upright, origin top left. The outline's box when there is an outline.
    var box: ImageBox
    /// nil when no mask really belongs to this detection.
    var shape: MeasuredShape?
}

/// People, cats and dogs in one camera image. The image is only read here; nothing keeps a reference to it.
struct SubjectDetector: Sendable {
    /// Working values, to be checked in the real room. Vision is stingier with people: a fully visible standing
    /// person in a test photo scored 0.55. The tracker still wants three images in a row.
    static let minPerson: Float = 0.4
    static let minAnimal: Float = 0.5

    func detect(in image: CVPixelBuffer, turn: ImageTurn, animalOutline: Bool) async throws -> [SeenSubject] {
        let handler = ImageRequestHandler(image, orientation: turn.exif)
        var humans = DetectHumanRectanglesRequest()
        humans.upperBodyOnly = false
        let (people, animals) = try await handler.perform(humans, RecognizeAnimalsRequest())

        var seen: [SeenSubject] = animals.compactMap { animal in
            // Vision also reports heads on their own ("CatHead"); those are not whole animals.
            guard animal.confidence >= Self.minAnimal, let label = animal.labels.first?.identifier.lowercased(),
                  let subject: Subject = label == "cat" ? .cat : label == "dog" ? .dog : nil else { return nil }
            return SeenSubject(subject: subject, confidence: animal.confidence, box: ImageBox(animal.boundingBox), shape: nil)
        }
        for person in people where person.confidence >= Self.minPerson {
            let box = ImageBox(person.boundingBox)
            // One body, two labels: the more certain one wins.
            if let rival = seen.firstIndex(where: { $0.subject != .person && $0.box.overlap(box) > 0.6 }) {
                if seen[rival].confidence >= person.confidence { continue }
                seen.remove(at: rival)
            }
            seen.append(SeenSubject(subject: .person, confidence: person.confidence, box: box, shape: nil))
        }

        // The mask models run only when there is something to outline; an empty room stays cheap.
        if seen.contains(where: { $0.subject == .person }), let masks = try await handler.perform(GeneratePersonInstanceMaskRequest()) {
            try attach(masks, to: &seen) { $0 == .person }
        }
        if animalOutline, seen.contains(where: { $0.subject != .person }), let masks = try await handler.perform(GenerateForegroundInstanceMaskRequest()) {
            try attach(masks, to: &seen) { $0 != .person }
        }
        return seen
    }

    /// Instance masks say nothing about what they show (the person mask also outlines a cat when no person is
    /// there), so a mask counts only where it agrees with a detection.
    private func attach(_ observation: InstanceMaskObservation, to seen: inout [SeenSubject], where matches: (Subject) -> Bool) throws {
        for instance in observation.allInstances.prefix(6) {
            guard let mask = SubjectMask(try observation.generateMask(for: IndexSet(integer: instance))) else { continue }
            for index in seen.indices where matches(seen[index].subject) {
                guard let shape = MaskOutline.measure(mask, detection: seen[index].box) else { continue }
                if let current = seen[index].shape, current.box.overlap(seen[index].box) >= shape.box.overlap(seen[index].box) { continue }
                seen[index].shape = shape
            }
        }
        for index in seen.indices { if let shape = seen[index].shape { seen[index].box = shape.box } }
    }
}

extension ImageTurn {
    var exif: CGImagePropertyOrientation { switch self { case .up: .up; case .down: .down; case .left: .left; case .right: .right } }
}

extension ImageBox {
    init(_ rect: NormalizedRect) {
        let r = rect.cgRect
        self.init(minX: Float(r.minX), minY: Float(1 - r.maxY), maxX: Float(r.maxX), maxY: Float(1 - r.minY))
    }
}

extension SubjectMask {
    /// `generateMask(for:)` gives one float per pixel, 1 inside.
    init?(_ buffer: CVPixelBuffer) {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent32Float,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer), stride = CVPixelBufferGetBytesPerRow(buffer)
        var inside = [Bool](repeating: false, count: width * height)
        for y in 0..<height {
            let row = (base + y * stride).assumingMemoryBound(to: Float.self)
            for x in 0..<width { inside[y * width + x] = row[x] > 0.5 }
        }
        self.init(width: width, height: height, isInside: inside)
    }
}
#endif
