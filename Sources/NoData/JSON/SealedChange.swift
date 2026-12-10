import Foundation

/// The on-disk form of one change in an encrypted JSON store: metadata in the clear, the document sealed alone.
struct SealedChange: Codable {
    let revision: UInt64
    let collection: String
    let id: String
    /// Base64 of the sealed document JSON; `null` for a delete. Always written, so encrypted lines are recognizable.
    let sealed: String?

    init(revision: UInt64, collection: String, id: String, sealed: String?) {
        self.revision = revision
        self.collection = collection
        self.id = id
        self.sealed = sealed
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        revision = try container.decode(UInt64.self, forKey: .revision)
        collection = try container.decode(String.self, forKey: .collection)
        id = try container.decode(String.self, forKey: .id)
        guard container.contains(.sealed) else {
            throw DecodingError.keyNotFound(
                CodingKeys.sealed, .init(codingPath: container.codingPath, debugDescription: "Not a sealed change")
            )
        }
        sealed = try container.decodeIfPresent(String.self, forKey: .sealed)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(revision, forKey: .revision)
        try container.encode(collection, forKey: .collection)
        try container.encode(id, forKey: .id)
        try container.encode(sealed, forKey: .sealed)
    }

    private enum CodingKeys: String, CodingKey {
        case revision, collection, id, sealed
    }
}
