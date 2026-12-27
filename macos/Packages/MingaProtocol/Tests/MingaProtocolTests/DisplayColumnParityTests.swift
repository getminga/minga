import Foundation
import MingaProtocol
import Testing

struct DisplayColumnParityTests {
    @Test func sharedColumnWidthsAndUTF16Boundaries() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixture = root.appendingPathComponent("test/fixtures/unicode/display_columns.tsv")
        let rows = try String(contentsOf: fixture, encoding: .utf8)
        for row in rows.split(separator: "\n") where !row.hasPrefix("#") {
            let fields = row.split(separator: "\t")
            try #require(fields.count == 2)
            let name = fields[0]
            let clusters = try fields[1].split(separator: " ").map { token in
                let pair = token.split(separator: ":")
                try #require(pair.count == 2)
                let scalars = try pair[0].split(separator: "+").map { hex in
                    let value = try #require(UInt32(hex, radix: 16))
                    return try #require(Unicode.Scalar(value))
                }
                let text = String(String.UnicodeScalarView(scalars))
                let width = try #require(Int(pair[1]))
                let character = try #require(text.first)
                #expect(GUIDisplayColumnMap.width(of: character) == width, "\(name): \(token)")
                return (text, width)
            }

            let text = clusters.map(\.0).joined()
            #expect(text.map(String.init) == clusters.map(\.0), "\(name): grapheme boundaries")
            let columns = GUIDisplayColumnMap(text)
            let expectedWidth = clusters.reduce(0) { $0 + $1.1 }
            #expect(columns.displayWidth == expectedWidth, "\(name): row width")

            var column = 0
            var offset = 0
            var previousColumn: Int?
            for (cluster, width) in clusters {
                let end = offset + cluster.utf16.count
                for unit in offset..<end {
                    #expect(columns.displayColumn(atUTF16Offset: unit) == column, "\(name): UTF-16 unit \(unit)")
                }
                if column != previousColumn && column < expectedWidth {
                    #expect(columns.utf16Offset(at: column) == offset, "\(name): display column \(column)")
                }
                if width == 2 {
                    #expect(columns.utf16Offset(at: column + 1) == offset, "\(name): inside wide cluster at \(column)")
                }
                previousColumn = column
                column += width
                offset = end
            }
            #expect(columns.utf16Offset(at: column) == offset, "\(name): end-of-row offset")
            #expect(columns.displayColumn(atUTF16Offset: offset) == column, "\(name): end-of-row column")
        }
    }
}
