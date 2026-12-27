import CoreGraphics
import Foundation

/// Distribui os slots numa grade; cada slot pode ocupar L×A células 16:9.
/// `columns == 0` = automático: testa várias grades e usa a que deixa os quadros maiores
/// (ocupa o máximo da janela sem distorcer a imagem).
enum GridLayout {
    typealias Item = (id: UUID, w: Int, h: Int)
    private typealias Cell = (id: UUID, row: Int, col: Int, w: Int, h: Int)

    static let aspect: CGFloat = 16.0 / 9.0
    static let maxAutoColumns = 8

    static func place(items: [Item], columns: Int, size: CGSize, gap: CGFloat) -> [UUID: CGRect] {
        guard !items.isEmpty, size.width > 1, size.height > 1 else { return [:] }
        let cols = columns > 0 ? columns : bestColumns(items: items, size: size, gap: gap)
        let (cells, rows) = pack(items, cols: cols)
        let cell = cellSize(cols: cols, rows: rows, size: size, gap: gap)

        let gridW = cell.width * CGFloat(cols) + gap * CGFloat(cols - 1)
        let gridH = cell.height * CGFloat(rows) + gap * CGFloat(rows - 1)
        let ox = max(0, (size.width - gridW) / 2)
        let oy = max(0, (size.height - gridH) / 2)

        // Todos 1×1 e última linha incompleta: centraliza essa linha (fica mais bonito).
        let allSingle = cells.allSatisfy { $0.w == 1 && $0.h == 1 }
        let lastRowCount = cells.filter { $0.row == rows - 1 }.count
        let lastRowShift: CGFloat = (allSingle && lastRowCount < cols)
            ? CGFloat(cols - lastRowCount) * (cell.width + gap) / 2 : 0

        var out: [UUID: CGRect] = [:]
        for c in cells {
            let shift = c.row == rows - 1 ? lastRowShift : 0
            out[c.id] = CGRect(x: ox + shift + CGFloat(c.col) * (cell.width + gap),
                               y: oy + CGFloat(c.row) * (cell.height + gap),
                               width: CGFloat(c.w) * cell.width + CGFloat(c.w - 1) * gap,
                               height: CGFloat(c.h) * cell.height + CGFloat(c.h - 1) * gap)
        }
        return out
    }

    /// Número de colunas que deixa os quadros maiores neste tamanho de janela.
    static func bestColumns(items: [Item], size: CGSize, gap: CGFloat) -> Int {
        let minCols = max(1, items.map { $0.w }.max() ?? 1)
        let area = items.reduce(0) { $0 + max(1, $1.w) * max(1, $1.h) }
        let maxCols = max(minCols, min(maxAutoColumns, area))
        var best = minCols
        var bestW: CGFloat = -1
        for cols in minCols...maxCols {
            let rows = pack(items, cols: cols).rows
            let w = cellSize(cols: cols, rows: rows, size: size, gap: gap).width
            if w > bestW + 0.5 {      // empate: fica com menos colunas
                bestW = w
                best = cols
            }
        }
        return best
    }

    private static func cellSize(cols: Int, rows: Int, size: CGSize, gap: CGFloat) -> CGSize {
        var w = (size.width - gap * CGFloat(cols - 1)) / CGFloat(cols)
        var h = w / aspect
        let needH = h * CGFloat(rows) + gap * CGFloat(rows - 1)
        if needH > size.height {
            h = max(10, (size.height - gap * CGFloat(rows - 1)) / CGFloat(rows))
            w = h * aspect
        }
        return CGSize(width: max(10, w), height: max(10, h))
    }

    private static func pack(_ items: [Item], cols: Int) -> (cells: [Cell], rows: Int) {
        var occ: [[Bool]] = []
        var cells: [Cell] = []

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
        return (cells, max(1, occ.count))
    }
}
