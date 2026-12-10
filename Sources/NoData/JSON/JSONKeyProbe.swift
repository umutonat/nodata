/// Decodes any JSON value without keeping it, so an object's keys can be read cheaply.
struct JSONKeyProbe: Decodable {
    init(from _: Decoder) {}
}
