import Foundation

/// 把 Library 序列化成 library.json 文本。
enum JSONOutput {
    static func encode(_ library: Library, pretty: Bool) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                                          : [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(library)
        return String(decoding: data, as: UTF8.self)
    }
}
