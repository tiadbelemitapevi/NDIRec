import SwiftUI

func formatMBps(fromMbps mbps: Double) -> String {
    let mb = mbps / 8
    if mb < 10 { return String(format: "%.1f MB/s", mb).replacingOccurrences(of: ".", with: ",") }
    return "\(Int(mb.rounded())) MB/s"
}

func loadColor(_ v: Double) -> Color {
    v > 90 ? .red : v > 70 ? .orange : v > 40 ? .yellow : .green
}

// MARK: - Barrinhas por núcleo

/// Um traço por núcleo: E = eficiência, P = desempenho. Altura = uso medido no último segundo.
struct CoreBarsView: View {
    let cores: [CoreLoad]
    var height: CGFloat = 14
    var barWidth: CGFloat = 4

    var body: some View {
        let e = cores.filter(\.efficiency)
        let p = cores.filter { !$0.efficiency }
        HStack(spacing: 6) {
            if !e.isEmpty { group("E", e) }
            if !p.isEmpty { group("P", p) }
        }
    }

    private func group(_ label: String, _ list: [CoreLoad]) -> some View {
        HStack(spacing: 3) {
            Text(label).font(.system(size: 8, weight: .heavy)).opacity(0.6)
            Canvas { ctx, size in
                let w = barWidth, gap: CGFloat = 1
                for (i, c) in list.enumerated() {
                    let x = CGFloat(i) * (w + gap)
                    ctx.fill(Path(CGRect(x: x, y: 0, width: w, height: size.height)), with: .color(.white.opacity(0.13)))
                    let h = max(1, size.height * CGFloat(min(100, c.load)) / 100)
                    ctx.fill(Path(CGRect(x: x, y: size.height - h, width: w, height: h)), with: .color(loadColor(c.load)))
                }
            }
            .frame(width: CGFloat(list.count) * (barWidth + 1) - 1, height: height)
        }
    }
}

// MARK: - Painel de detalhes

struct SystemMonitorView: View {
    @ObservedObject var stats: StatsStore
    @EnvironmentObject var model: AppModel

    var body: some View {
        let s = stats.stats
        let t = s.tel
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                cpuSection(t)
                appSection(s, t)
                gpuMemSection(t)
                networkSection(s, t)
                disksSection(s)
                encodeSection(s)
                Text("Atualiza a cada segundo. Medido no próprio Mac: tiques de cada núcleo, GPU (IOAccelerator, a mesma fonte do Monitor de Atividade), contadores da placa de rede, estatísticas do disco físico e crescimento real dos arquivos gravados. O teto de ProRes e H.264/HEVC é estimado até você rodar o teste de capacidade.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .padding(14)
        }
        .frame(width: 480)
        .frame(maxHeight: 640)
    }

    private func header(_ title: String, _ icon: String) -> some View {
        Label(title, systemImage: icon).font(.system(size: 12, weight: .bold))
    }

    private func row(_ label: String, _ value: String, color: Color? = nil) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value).foregroundStyle(color ?? .primary).multilineTextAlignment(.trailing)
        }
        .font(.system(size: 11).monospacedDigit())
    }

    // Processador
    private func cpuSection(_ t: TelemetrySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            header("Processador — \(Estimator.chipName)", "cpu")
            row("Mac inteiro", "\(Int(t.systemCPU))%", color: loadColor(t.systemCPU))
            if t.effCount > 0 {
                row("\(t.effCount) núcleos de eficiência (média)", "\(Int(t.effAvg))%", color: loadColor(t.effAvg))
            }
            row("\(t.perfCount) núcleos de desempenho (média)", "\(Int(t.perfAvg))%", color: loadColor(t.perfAvg))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 46), spacing: 4)], spacing: 4) {
                ForEach(coreLabels(t.cores)) { item in
                    let c = item.core
                    let label = item.label
                    VStack(spacing: 2) {
                        ZStack(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 2).fill(Color.secondary.opacity(0.18))
                            RoundedRectangle(cornerRadius: 2).fill(loadColor(c.load))
                                .frame(height: max(1, 26 * CGFloat(min(100, c.load)) / 100))
                        }
                        .frame(width: 14, height: 26)
                        Text(label).font(.system(size: 9, weight: .semibold))
                        Text("\(Int(c.load))%").font(.system(size: 9).monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
            Text("Recepção, exibição e gravação rodam com prioridade alta (núcleos de desempenho). Medições, web e conversões ficam nos de eficiência.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private struct CoreItem: Identifiable {
        let core: CoreLoad
        let label: String
        var id: Int { core.index }
    }

    private func coreLabels(_ cores: [CoreLoad]) -> [CoreItem] {
        var e = 0, p = 0
        return cores.map { c in
            if c.efficiency { e += 1; return CoreItem(core: c, label: "E\(e)") }
            p += 1; return CoreItem(core: c, label: "P\(p)")
        }
    }

    // NDI Rec e processos filhos
    private func appSection(_ s: GlobalStats, _ t: TelemetrySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            header("NDI Rec", "app.badge")
            ForEach(t.processes) { p in
                row(p.count > 1 ? "\(p.name) ×\(p.count)" : p.name,
                    "CPU \(Int(p.cpu.rounded()))% · \(formatBytes(Int64(p.memory)))")
            }
            row("Total do app", "\(Int(t.appCPU.rounded()))% · \(String(format: "%.1f", s.appCPU).replacingOccurrences(of: ".", with: ","))% do Mac · \(formatBytes(Int64(t.appMemory)))")
            Text("CPU como no Monitor de Atividade: 100% = um núcleo inteiro. Inclui as gravações NDI nativas e as conversões.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func gpuMemSection(_ t: TelemetrySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            header("GPU, memória, temperatura e energia", "memorychip")
            if let g = t.gpu {
                row("GPU (exibição dos quadros, efeitos de outros apps)", "\(Int(g))%", color: loadColor(g))
            } else {
                row("GPU", "indisponível neste Mac")
            }
            let pressure: (String, Color) = t.memPressure >= 4 ? ("crítica", .red) : t.memPressure == 2 ? ("alta", .orange) : ("normal", .green)
            row("Memória usada", "\(formatBytes(Int64(t.memUsed))) de \(formatBytes(Int64(t.memTotal)))")
            row("Pressão de memória", pressure.0, color: pressure.1)
            let thermal: (String, Color) = [("normal", Color.green), ("morno", Color.green),
                                            ("quente — desempenho reduzido", Color.orange),
                                            ("crítica — desempenho muito reduzido", Color.red)][min(3, max(0, t.thermal))]
            row("Temperatura (macOS)", thermal.0, color: thermal.1)
            row("Energia", (t.onBattery ? "bateria" : "tomada") + (t.lowPowerMode ? " · Modo de Pouca Energia" : ""),
                color: t.onBattery || t.lowPowerMode ? .orange : nil)
            Button("Abrir registro de eventos (hora de cada problema)") { EventLog.openFolder() }
                .font(.system(size: 11))
        }
    }

    private func networkSection(_ s: GlobalStats, _ t: TelemetrySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            header("Rede (medida na placa)", "network")
            if t.interfaces.isEmpty {
                row("Interfaces", "sem tráfego")
            }
            ForEach(t.interfaces) { i in
                let pct = i.linkMbps > 0 ? " · \(Int(i.inMbps / i.linkMbps * 100))% do link" : ""
                row("\(i.name) (\(i.bsd))\(i.linkMbps > 0 ? " · " + formatLink(i.linkMbps) : "")",
                    "↓ \(formatMbps(i.inMbps)) · ↑ \(formatMbps(i.outMbps))\(pct)",
                    color: i.linkMbps > 0 && i.inMbps > 0.8 * i.linkMbps ? .orange : nil)
            }
            if s.forecastMode && s.networkForecastMbps > s.networkMbps + 1 {
                row("Previsão ao começar a gravar", "↓ ≈ \(formatMbps(s.networkForecastMbps))")
                Text("Cada gravação NDI nativa abre mais uma conexão completa por destino. ProRes e H.264 já recebem em banda cheia.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func disksSection(_ s: GlobalStats) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            header("Discos de gravação", "internaldrive")
            if s.volumes.isEmpty {
                row("Destinos", "nenhum quadro pronto para gravar")
            }
            ForEach(s.volumes) { v in
                VStack(alignment: .leading, spacing: 3) {
                    Text(v.name).font(.system(size: 11, weight: .semibold))
                    row("Livre agora", formatBytes(v.freeBytes)
                        + (v.freeWithPurgeable > v.freeBytes + 1_000_000_000 ? " (+\(formatBytes(v.freeWithPurgeable - v.freeBytes)) que o macOS pode liberar)" : ""))
                    if let m = v.appMeasuredMbps {
                        row("NDI Rec gravando (medido)", formatMBps(fromMbps: m))
                    } else {
                        row(s.forecastMode
                            ? (v.estimateMeasured ? "NDI Rec vai gravar (medido antes)" : "NDI Rec vai gravar (previsto)")
                            : "NDI Rec gravando (medindo…)",
                            "≈ " + formatMBps(fromMbps: v.estimatedMbps))
                    }
                    if let d = v.freeDropMbps, !s.forecastMode {
                        row("Queda do espaço livre (todos os apps)", formatMBps(fromMbps: d))
                    }
                    if let io = v.io {
                        row("Disco físico \(io.bsd) (todos os apps)",
                            "grava \(formatMBps(fromMbps: io.writeMBps * 8)) · lê \(formatMBps(fromMbps: io.readMBps * 8))"
                            + (io.writeLatencyMs.map { String(format: " · %.1f ms/escrita", $0).replacingOccurrences(of: ".", with: ",") } ?? ""))
                    }
                    row("Cabe", formatHoursMinutes(v.remainingSec) + (v.measured ? " (pela taxa medida agora)" : v.estimateMeasured ? " (por taxas medidas antes)" : " (estimado)"),
                        color: v.remainingSec < 3600 ? .orange : nil)
                }
            }
        }
    }

    private func encodeSection(_ s: GlobalStats) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            header("Codificação", "film.stack")
            encodeRows("ProRes", s.proRes, capacity: Estimator.proResCapacityMpx, measuredCap: Estimator.proResCapacityMeasured,
                       engine: Estimator.hasProResEngine ? "\(Estimator.proResEngines) motor\(Estimator.proResEngines > 1 ? "es" : "") ProRes" : "sem motor ProRes (software)")
            encodeRows("H.264/HEVC", s.h26x, capacity: Estimator.h26xCapacityMpx, measuredCap: Estimator.h26xCapacityMeasured,
                       engine: "Media Engine")
            Text("Gravação NDI nativa não usa codificador: só copia o fluxo que chega pela rede.")
                .font(.caption2).foregroundStyle(.secondary)
            CapacityTestView(test: model.capacityTest, compact: true)
        }
    }

    @ViewBuilder
    private func encodeRows(_ name: String, _ e: EncodeStat, capacity: Double, measuredCap: Bool, engine: String) -> some View {
        if e.streams > 0 {
            row("\(name): \(e.streams) fluxo\(e.streams > 1 ? "s" : "")\(e.measured ? " (medido)" : " (previsto)")",
                "\(Int(e.mpxPerSec)) Mpx/s · \(Int(e.load * 100))% do teto \(measuredCap ? "medido" : "estimado") de \(Int(capacity)) Mpx/s",
                color: e.load > (measuredCap ? 0.85 : 1) ? .orange : nil)
            if e.measured {
                row("  atraso médio · fila · \(engine)",
                    "\(Int(e.latencyMs.rounded())) ms · \(e.queue) · \(e.hardware == false ? "software" : "hardware")")
            }
        } else {
            row(name, "sem uso")
        }
    }
}

// MARK: - Teste de capacidade

/// Mostra o teto de codificação (medido ou estimado) e o botão do teste.
struct CapacityTestView: View {
    @ObservedObject var test: CapacityTest
    @EnvironmentObject var model: AppModel
    var compact = false

    private func line(_ name: String, measured: Bool, value: Double, estimate: Double, format: String) -> String {
        let cams = Int((value * 0.85 / Estimator.mpx1080p60).rounded(.down))
        if measured {
            return "\(name): teto medido \(Int(value)) Mpx/s\(format.isEmpty ? "" : " em \(format)") ≈ \(cams) câmeras 1080p60 com folga de 15%"
        }
        return "\(name): teto estimado \(Int(estimate)) Mpx/s (ainda não medido neste Mac)"
    }

    var body: some View {
        let c = model.config
        VStack(alignment: .leading, spacing: 6) {
            Text(line("ProRes", measured: Estimator.proResCapacityMeasured, value: Estimator.measuredProResMpx,
                      estimate: Estimator.proResCapacityEstimate, format: c.capacityProResFormat))
            Text(line("H.264/HEVC", measured: Estimator.h26xCapacityMeasured, value: Estimator.measuredH26xMpx,
                      estimate: Estimator.h26xCapacityEstimate, format: c.capacityH26xFormat))
            if c.capacityTestedAt > 0 && c.capacityChip == Estimator.chipName {
                Text("Medido em \(Date(timeIntervalSince1970: c.capacityTestedAt).formatted(date: .abbreviated, time: .shortened)).")
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                if test.isRunning {
                    ProgressView(value: test.progress).frame(width: compact ? 120 : 180)
                    Text(test.status).monospacedDigit()
                    Button("Cancelar") { test.cancel() }
                } else {
                    Button(Estimator.proResCapacityMeasured ? "Medir de novo" : "Medir o teto real deste Mac") {
                        model.runCapacityTest()
                    }
                    .disabled(model.recordingCount > 0 || model.rehearsal.isActive)
                    if case .failed(let msg) = test.phase { Text(msg).foregroundStyle(.orange) }
                    if Estimator.proResCapacityMeasured && !compact {
                        Button("Voltar à estimativa") { model.clearCapacity() }
                    }
                }
            }
            if !compact {
                Text("O teste dura cerca de \(Int(CapacityTest.totalSeconds)) segundos. Ele usa o mesmo codificador e as mesmas configurações da gravação, com \(CapacityTest.proResStreams) fluxos 1080p ProRes e \(CapacityTest.h26xStreams) de H.264/HEVC ao mesmo tempo, até os motores não darem mais conta. O resultado vira o teto (100%) do percentual. Só roda com nada gravando; não use durante um evento.")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 11))
    }
}
