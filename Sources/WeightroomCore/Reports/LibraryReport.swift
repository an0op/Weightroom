import Foundation

/// Generates a standalone HTML inventory snapshot of the model library —
/// the artifact behind "Share Report". Self-contained: inline CSS, no assets.
public enum LibraryReport {

    public static func html(records: [ModelRecord], generatedAt: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short

        let totalBytes = records.reduce(0) { $0 + $1.totalBytes }
        let exclusiveBytes = records.reduce(0) { $0 + $1.exclusiveBytes }

        var rows = ""
        let sorted = records.sorted { $0.totalBytes > $1.totalBytes }
        for record in sorted {
            let statusColor: String
            switch record.status {
            case .complete: statusColor = "#22c55e"
            case .partial: statusColor = "#f59e0b"
            case .broken: statusColor = "#ef4444"
            case .empty: statusColor = "#9ca3af"
            }
            let quant = record.quant?.label ?? "—"
            let modified = record.modifiedAt.map { formatter.string(from: $0) } ?? "—"
            rows += """
            <tr>
              <td>\(escape(record.displayName))</td>
              <td>\(escape(record.publisher ?? "—"))</td>
              <td>\(escape(record.source.label))</td>
              <td>\(escape(record.format.label))</td>
              <td>\(escape(quant))</td>
              <td class="num">\(escape(SizeFormat.string(record.totalBytes)))</td>
              <td><span class="dot" style="background:\(statusColor)"></span>\(escape(statusLabel(record.status)))</td>
              <td class="dim">\(escape(modified))</td>
            </tr>

            """
        }

        return """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>Weightroom Library Report</title>
        <style>
          :root { color-scheme: dark; }
          body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
                 background: #0e0f13; color: #e8e8ee; margin: 0; padding: 32px; }
          h1 { font-size: 22px; margin: 0 0 4px; }
          .sub { color: #9a9aa6; font-size: 13px; margin-bottom: 24px; }
          .cards { display: flex; gap: 12px; margin-bottom: 24px; flex-wrap: wrap; }
          .card { background: #17181f; border: 1px solid #262733; border-radius: 12px;
                  padding: 14px 18px; min-width: 140px; }
          .card .label { color: #9a9aa6; font-size: 12px; margin-bottom: 4px; }
          .card .value { font-size: 20px; font-weight: 700; }
          table { width: 100%; border-collapse: collapse; font-size: 13px; }
          th { text-align: left; color: #9a9aa6; font-weight: 600; padding: 8px 10px;
               border-bottom: 1px solid #262733; }
          td { padding: 8px 10px; border-bottom: 1px solid #1d1e28; }
          td.num { text-align: right; font-variant-numeric: tabular-nums; }
          td.dim, .dim { color: #77777f; }
          .dot { display: inline-block; width: 8px; height: 8px; border-radius: 50%;
                 margin-right: 6px; }
          tr:hover td { background: #15161d; }
        </style>
        </head>
        <body>
        <h1>🏋️ Weightroom Library Report</h1>
        <div class="sub">Generated \(escape(formatter.string(from: generatedAt)))</div>
        <div class="cards">
          <div class="card"><div class="label">Models</div><div class="value">\(records.count)</div></div>
          <div class="card"><div class="label">Attributed</div><div class="value">\(escape(SizeFormat.string(totalBytes)))</div></div>
          <div class="card"><div class="label">Exclusive</div><div class="value">\(escape(SizeFormat.string(exclusiveBytes)))</div></div>
        </div>
        <table>
          <thead><tr>
            <th>Name</th><th>Publisher</th><th>Source</th><th>Format</th>
            <th>Quant</th><th style="text-align:right">Size</th><th>Status</th><th>Modified</th>
          </tr></thead>
          <tbody>
          \(rows)
          </tbody>
        </table>
        </body>
        </html>

        """
    }

    private static func statusLabel(_ status: ModelStatus) -> String {
        switch status {
        case .complete: return "complete"
        case .partial: return "partial"
        case .broken: return "broken"
        case .empty: return "empty"
        }
    }

    private static func escape(_ string: String) -> String {
        string.replacingOccurrences(of: "&", with: "&amp;")
              .replacingOccurrences(of: "<", with: "&lt;")
              .replacingOccurrences(of: ">", with: "&gt;")
              .replacingOccurrences(of: "\"", with: "&quot;")
    }
}