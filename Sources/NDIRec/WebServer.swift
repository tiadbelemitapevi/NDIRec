import Foundation
import Network

/// Servidor HTTP mínimo para controle pelo celular/navegador.
final class WebServer {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "ndirec.web")
    private weak var model: AppModel?

    init(model: AppModel) { self.model = model }

    func start(port: Int) throws {
        guard let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            throw RecError.msg("Porta inválida")
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let l = try NWListener(using: params, on: p)
        l.newConnectionHandler = { [weak self] c in
            guard let self else { c.cancel(); return }
            self.accept(c)
        }
        l.start(queue: queue)
        listener = l
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func accept(_ c: NWConnection) {
        c.start(queue: queue)
        receive(c, buffer: Data())
    }

    private func receive(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { c.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[buf.startIndex..<r.lowerBound], as: UTF8.self)
                self.route(head, c)
            } else if done || error != nil || buf.count > 65536 {
                c.cancel()
            } else {
                self.receive(c, buffer: buf)
            }
        }
    }

    private func route(_ head: String, _ c: NWConnection) {
        let firstLine = head.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return send(c, 400, "text/plain", Data("bad request".utf8)) }
        let method = String(parts[0])
        let comps = URLComponents(string: String(parts[1]))
        let path = comps?.path ?? "/"
        let pin = comps?.queryItems?.first(where: { $0.name == "pin" })?.value ?? ""

        if path == "/" || path == "/index.html" {
            return send(c, 200, "text/html; charset=utf-8", Data(WebPage.html.utf8))
        }

        DispatchQueue.main.async { [weak self] in
            guard let self, let model = self.model else { return }
            let required = model.config.webPIN.trimmingCharacters(in: .whitespaces)
            if !required.isEmpty && pin != required {
                self.queue.async { self.send(c, 401, "application/json", Data("{\"error\":\"pin\"}".utf8)) }
                return
            }
            let segs = path.split(separator: "/").map(String.init)   // ["api", ...]

            // GET /api/slot/<id>/thumb.jpg  -> gera JPEG fora da main
            if method == "GET", segs.count == 4, segs[0] == "api", segs[1] == "slot", segs[3] == "thumb.jpg",
               let id = UUID(uuidString: segs[2]), let e = model.engine(id) {
                self.queue.async {
                    if let jpg = e.snapshotJPEG() {
                        self.send(c, 200, "image/jpeg", jpg)
                    } else {
                        self.send(c, 404, "text/plain", Data("sem imagem".utf8))
                    }
                }
                return
            }

            var ok = true
            if method == "POST" {
                if segs == ["api", "start"] {
                    model.startAll()
                } else if segs == ["api", "stop"] {
                    model.stopAll()
                } else if segs.count == 4, segs[0] == "api", segs[1] == "slot",
                          let id = UUID(uuidString: segs[2]), let e = model.engine(id) {
                    if segs[3] == "start" { model.startRecording(e) }
                    else if segs[3] == "stop" { model.stopRecording(e) }
                    else { ok = false }
                } else {
                    ok = false
                }
            } else if !(method == "GET" && segs == ["api", "state"]) {
                ok = false
            }
            guard ok else {
                self.queue.async { self.send(c, 404, "application/json", Data("{\"error\":\"not found\"}".utf8)) }
                return
            }
            let body = self.stateJSON(model)
            self.queue.async { self.send(c, 200, "application/json", body) }
        }
    }

    private func stateJSON(_ m: AppModel) -> Data {
        let now = Date()
        let slots: [[String: Any]] = m.config.slots.compactMap { (cfg) -> [String: Any]? in
            guard let e = m.engine(cfg.id) else { return nil }
            let levels = e.meter.levels.prefix(16).map { l -> Double in
                let db = 20 * log10(Double(max(l, 1e-6)))
                return (db * 10).rounded() / 10
            }
            return [
                "id": cfg.id.uuidString,
                "name": cfg.name,
                "source": cfg.sourceName,
                "mode": cfg.mode.rawValue,
                "format": cfg.format.shortLabel,
                "visible": cfg.visible,
                "connected": e.rt.connected,
                "receiving": e.rt.signal.showsPicture,
                "video": e.rt.video.description,
                "recording": e.isRecording,
                "elapsed": e.recordStart.map { now.timeIntervalSince($0) } ?? 0,
                "levels": levels,
                "listening": m.monitoredSlot == cfg.id,
                "dropped": e.rt.encDropped,
                "error": e.lastError ?? "",
                "canRecord": m.canRecord(e),
            ]
        }
        let vols: [[String: Any]] = m.stats.volumes.map { (v) -> [String: Any] in
            ["name": v.name, "free": formatBytes(v.freeBytes),
             "mbps": Int(v.writeMbps), "mbs": Int((v.writeMbps / 8).rounded()),
             "measured": v.measured, "remaining": formatHoursMinutes(v.remainingSec)]
        }
        let t = m.stats.tel
        let alerts: [[String: Any]] = m.stats.alerts.map { (a) -> [String: Any] in ["text": a.text, "critical": a.critical] }
        let obj: [String: Any] = [
            "recording": m.isAnyRecording,
            "forecast": m.stats.forecastMode,
            "cpu": Int(m.stats.systemCPU),
            "cpuE": Int(t.effAvg),
            "cpuP": Int(t.perfAvg),
            "appCpu": Int(m.stats.appCPU),
            "gpu": t.gpu.map { Int($0) } ?? -1,
            "memUsed": formatBytes(Int64(t.memUsed)),
            "memTotal": formatBytes(Int64(t.memTotal)),
            "network": Int(m.stats.networkMbps),
            "networkForecast": Int(m.stats.networkForecastMbps),
            "slots": slots,
            "volumes": vols,
            "alerts": alerts,
        ]
        return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
    }

    private func send(_ c: NWConnection, _ status: Int, _ type: String, _ body: Data) {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 401: reason = "Unauthorized"
        case 404: reason = "Not Found"
        default: reason = "Bad Request"
        }
        var d = Data(("HTTP/1.1 \(status) \(reason)\r\n" +
                      "Content-Type: \(type)\r\n" +
                      "Content-Length: \(body.count)\r\n" +
                      "Cache-Control: no-store\r\n" +
                      "Connection: close\r\n\r\n").utf8)
        d.append(body)
        c.send(content: d, completion: .contentProcessed { _ in c.cancel() })
    }
}
