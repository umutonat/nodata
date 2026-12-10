/// Rebuilds a change header from sealed metadata without decrypting the document.
struct ChangeShape: Encodable {
    let revision: UInt64
    let collection: String
    let id: String
    let fields: [String: JSONValue]?

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(revision, forKey: .revision)
        try container.encode(collection, forKey: .collection)
        try container.encode(id, forKey: .id)
        try container.encode(fields, forKey: .fields)
    }

    private enum CodingKeys: String, CodingKey {
        case revision, collection, id, fields
    }
}
