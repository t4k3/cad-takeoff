import Foundation

/// What a whole folder of designs exported from Fusion gave: how many bodies came in editable,
/// how many stayed meshes, and the reasons ranked by how many bodies and features they hold
/// back. The list to choose what to convert next from, measured on the user's own parts.
public struct FusionSurvey: Sendable, Equatable {
    public struct File: Sendable, Equatable {
        public var name: String
        public var editable: Int
        public var meshes: Int
        /// Why there is nothing to say about its history (none in the file, not readable).
        public var note: String?
    }

    /// The designs that came from Fusion (the others are counted in `native`).
    public private(set) var files: [File] = []
    public private(set) var native = 0
    /// Bodies that stayed meshes, by the first feature on them that was not converted.
    public private(set) var bodyCauses: [String: Int] = [:]
    /// Features not converted, by reason.
    public private(set) var featureReasons: [String: Int] = [:]

    public init() {}

    /// One design file (.ftk) with its name as it should be listed.
    public mutating func add(_ name: String, data: Data) {
        struct Envelope: Decodable { let fusion: FusionTimeline?; let fusionError: String? }
        guard let doc = try? JSONDecoder().decode(CADDocument.self, from: data) else {
            files.append(File(name: name, editable: 0, meshes: 0, note: "file non leggibile"))
            return
        }
        let meshes = doc.features.filter { if case .importedMesh = $0.kind { true } else { false } }
        let fromFusion = meshes.contains { f in
            if case let .importedMesh(m) = f.kind { m.source.hasSuffix(".f3d") || m.source.hasSuffix(".f3z") } else { false }
        }
        let envelope = try? JSONDecoder().decode(Envelope.self, from: data)
        guard let timeline = envelope?.fusion else {
            if fromFusion {
                files.append(File(name: name, editable: 0, meshes: meshes.count,
                                  note: envelope?.fusionError ?? "senza cronologia nel file (esportato con un add-in vecchio)"))
            } else {
                native += 1
            }
            return
        }
        let report = FusionImport.convert(timeline, meshes: meshes).1
        files.append(File(name: name, editable: report.editable.count, meshes: report.meshes.count, note: nil))
        for s in report.skipped { featureReasons[Self.reason(s), default: 0] += 1 }
        for body in report.meshes {
            let first = (report.causes[body] ?? []).first.map { Self.reason($0) } ?? "nessuna feature convertita produce il corpo"
            bodyCauses[first, default: 0] += 1
        }
    }

    /// «Estrusione4: tipo SweepFeature non ancora convertito» → the reason alone, the same for
    /// every feature and body it happens to (names of bodies taken out, types kept).
    static func reason(_ line: String) -> String {
        // A shape that came out different has its own measure and place in the line: one reason.
        if line.hasPrefix("ricostruito con volume e ingombro giusti") { return "forma diversa da quella di Fusion dopo la ricostruzione" }
        var text = line
        if let r = line.range(of: ": ") { text = String(line[r.upperBound...]) }
        guard text.hasPrefix("corpo") || text.hasPrefix("copie di") || text.hasPrefix("le feature") else { return text }
        var out = "", inside = false
        for ch in text {
            if ch == "«" { inside = true; out += "«…" } else if ch == "»" { inside = false; out.append(ch) } else if !inside { out.append(ch) }
        }
        return out
    }

    public var editable: Int { files.reduce(0) { $0 + $1.editable } }
    public var meshes: Int { files.reduce(0) { $0 + $1.meshes } }

    public var headline: String {
        let all = editable + meshes
        let share = all > 0 ? Int((100.0 * Double(editable) / Double(all)).rounded()) : 0
        return "Da Fusion: \(files.count) disegni, \(editable) corpi modificabili su \(all) (\(share) %)"
    }

    /// The whole survey as text (rapporto-import-fusion.txt).
    public var text: String {
        func ranked(_ counts: [String: Int]) -> [String] {
            counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
                .map { String(format: "%6d  ", $0.value) + $0.key }
        }
        let withHistory = files.filter { $0.note == nil }
        var lines = [headline,
                     "Disegni tutti modificabili: \(withHistory.filter { $0.meshes == 0 && $0.editable > 0 }.count)"
                        + ", in parte: \(withHistory.filter { $0.meshes > 0 && $0.editable > 0 }.count)"
                        + ", solo mesh: \(withHistory.filter { $0.editable == 0 }.count)"
                        + ", senza cronologia: \(files.count - withHistory.count)"]
        if native > 0 { lines.append("Disegni non venuti da Fusion (non contati): \(native)") }
        if !bodyCauses.isEmpty { lines += ["", "CORPI RIMASTI MESH, PER PRIMA CAUSA"] + ranked(bodyCauses) }
        if !featureReasons.isEmpty { lines += ["", "FEATURE NON CONVERTITE, PER MOTIVO"] + ranked(featureReasons) }
        lines += ["", "DISEGNI"]
        for f in files {
            lines.append("  \(f.name): " + (f.note.map { "solo mesh (\(f.meshes)), \($0)" } ?? "\(f.editable) modificabili, \(f.meshes) mesh"))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
