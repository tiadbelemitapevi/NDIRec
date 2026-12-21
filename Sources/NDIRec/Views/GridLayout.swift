import CoreGraphics
import Foundation

/// Distribui os slots numa grade de N colunas; cada slot pode ocupar L×A células.
enum GridLayout {
    static func place(items: [(id: UUID, w: Int, h: Int)], columns: Int,
                      size: CGSize, gap: CGFloat) -> [UUID: CGRect] {
        let cols = max(1, columns)
        var occ: [[Bool]] = []
        var cells: [(UUID, Int, Int, Int, Int)] = []   // id, linha, coluna, l, a

        func ensureRows(_ n: Int) {
            while occ.count < n { occ.append([Bool](repeating: false, count: cols)) }
        }
        func fits(_ r: Int, _ c: Int, _ w: Int, _ h: Int) -> Bool {
            if c + w > cols { return false }
            for rr in r..<(r + h) where rr < occ.count {
                for cc in c..<(c + w) where occ[rr][cc] { return false }
            }
            return true
        }

        for it in items {
            let w = min(max(1, it.w), cols), h = min(max(1, it.h), 8)
            var r = 0
            var placed = false
            while !placed {
                for c in 0..<cols where fits(r, c, w, h) {
                    ensureRows(r + h)
                    for rr in r..<(r + h) { for cc in c..<(c + w) { occ[rr][cc] = true } }
                    cells.append((it.id, r, c, w, h))
                    placed = true
                    break
                }
                if !placed { r += 1 }
            }
        }

        let rows = max(1, occ.count)
        let aspect: CGFloat = 16.0 / 9.0
        var cellW = (size.width - gap * CGFloat(cols - 1)) / CGFloat(cols)
        var cellH = cellW / aspect
        let needH = cellH * CGFloat(rows) + gap * CGFloat(rows - 1)
        if needH > size.height {
            cellH = max(10, (size.height - gap * CGFloat(rows - 1)) / CGFloat(rows))
            cellW = cellH * aspect
        }
        let gridW = cellW * CGFloat(cols) + gap * CGFloat(cols - 1)
        let gridH = cellH * CGFloat(rows) + gap * CGFloat(rows - 1)
        let ox = max(0, (size.width - gridW) / 2)
        let oy = max(0, (size.height - gridH) / 2)

        var out: [UUID: CGRect] = [:]
        for (id, r, c, w, h) in cells {
            out[id] = CGRect(x: ox + CGFloat(c) * (cellW + gap),
                             y: oy + CGFloat(r) * (cellH + gap),
                             width: CGFloat(w) * cellW + CGFloat(w - 1) * gap,
                             height: CGFloat(h) * cellH + CGFloat(h - 1) * gap)
        }
        return out
    }
}
