import AppKit
import CADCore
import SwiftUI

struct StatusBar: View {
    @Environment(DesignModel.self) private var model
    @Environment(WorkspaceState.self) private var workspace
    @Environment(CircuitModel.self) private var circuits
    @State private var showImportReport = false

    var body: some View {
        HStack(spacing: 14) {
            if workspace.tab == .circuits {
                // CIRCUITI: the circuit's messages and counts, never the 3D design's.
                Text(circuits.message).lineLimit(1)
                Spacer()
                if let design = circuits.design {
                    let errors = circuits.issues.filter { $0.severity == .error }.count
                    let warnings = circuits.issues.count - errors
                    if let m = design.manufacturing {
                        // An imported board: its parts and the lot shown; no nets or routing here.
                        Label("\(m.components.count) componenti", systemImage: "cpu")
                        Label("\(m.activeLot?.fittedComponentIDs.count ?? 0) montati · \(m.activeLot?.name ?? "")", systemImage: "checkmark.square")
                            .help("Componenti montati nel lotto mostrato; gli esclusi restano sulla scheda")
                        Label("\(m.lots.count) lott\(m.lots.count == 1 ? "o" : "i")", systemImage: "square.stack")
                    } else {
                        Label("\(design.components.count) componenti", systemImage: "cpu")
                        Label("\(design.nets.count) reti", systemImage: "point.3.connected.trianglepath.dotted")
                        Label("\(circuits.board?.airwires.count ?? 0) da sbrogliare", systemImage: "line.diagonal")
                            .help("Collegamenti logici ancora senza pista")
                    }
                    if errors > 0 { Label("\(errors) errori", systemImage: "xmark.octagon").foregroundStyle(.red) }
                    if warnings > 0 { Label("\(warnings) avvisi", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                    Text("mm · vista dall'alto")
                }
            } else {
                Text(model.statusMessage).lineLimit(1)
                // A design that came from Fusion: the whole report, not only the line above.
                if let details = model.document.importDetails {
                    Button { showImportReport = true } label: { Label("Rapporto import", systemImage: "doc.text.magnifyingglass") }
                        .buttonStyle(.plain)
                        .foregroundStyle(Theme.Palette.accent)
                        .help("Cosa è arrivato modificabile da Fusion, cosa come mesh e perché")
                        .sheet(isPresented: $showImportReport) { ImportReportSheet(text: details) }
                }
                Spacer()
                let stats = model.stats()
                // The volume the Parametri panel gives: on the true surfaces once every visible
                // body's is known for this revision, the facets' meanwhile.
                let visible = model.evaluation().bodies.filter(\.isVisible)
                let exact = visible.compactMap { model.exactVolume(of: $0.id) }
                let volume = !visible.isEmpty && exact.count == visible.count ? exact.reduce(0, +) : stats.volume
                Label("\(stats.bodies) corpi", systemImage: "shippingbox")
                Label("\(stats.triangles) triangoli", systemImage: "triangle")
                Label(String(format: "%.2f cm³", volume / 1000), systemImage: "cube.transparent")
                    .task(id: model.designRevision) { model.requestExactVolumes() }
                Text("mm · Z↑")
            }
            Divider().frame(height: 12)
            MCPStatusButton()
            Divider().frame(height: 12)
            Text(AppVersion.short).help(AppVersion.long).textSelection(.enabled)
        }
        .labelStyle(.titleAndIcon)
        .font(.system(size: 10.5).monospacedDigit())
        .foregroundStyle(Theme.Palette.textSecondary)
        .padding(.horizontal, 10)
        .frame(height: Theme.Metrics.statusHeight)
        .background(Theme.Palette.panel)
    }
}

/// «Rapporto import»: every body that came in editable, every one that stayed a mesh with the
/// features that kept it so, what was converted differently and what Fusion could not give.
private struct ImportReportSheet: View {
    let text: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Rapporto import da Fusion", systemImage: "doc.text.magnifyingglass").font(.headline)
            ScrollView {
                Text(text)
                    .font(.system(size: 11.5, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 260)
            HStack {
                Button("Copia") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                Spacer()
                Button("Chiudi") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 620, height: 440)
    }
}
