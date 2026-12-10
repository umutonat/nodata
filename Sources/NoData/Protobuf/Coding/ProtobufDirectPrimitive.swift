/// Leaf types decoded straight from a `Value` message, without creating a nested `Decoder`.
protocol ProtobufDirectPrimitive {
    init?(scalar: ProtobufWireScalar, buffer: UnsafeRawBufferPointer) throws
}

extension Bool: ProtobufDirectPrimitive {
    init?(scalar: ProtobufWireScalar, buffer _: UnsafeRawBufferPointer) {
        guard case let .bool(value) = scalar else { return nil }
        self = value
    }
}

extension String: ProtobufDirectPrimitive {
    init?(scalar: ProtobufWireScalar, buffer: UnsafeRawBufferPointer) throws {
        guard case let .string(range) = scalar else { return nil }
        self = try ProtobufWireScalar.string(buffer, range)
    }
}

extension Double: ProtobufDirectPrimitive {
    init?(scalar: ProtobufWireScalar, buffer _: UnsafeRawBufferPointer) {
        guard let value = scalar.double else { return nil }
        self = value
    }
}

extension Float: ProtobufDirectPrimitive {
    init?(scalar: ProtobufWireScalar, buffer _: UnsafeRawBufferPointer) {
        guard let value = scalar.double else { return nil }
        self = Float(value)
    }
}

extension Int: ProtobufDirectPrimitive {
    init?(scalar: ProtobufWireScalar, buffer _: UnsafeRawBufferPointer) {
        guard let value = scalar.integer(Self.self) else { return nil }
        self = value
    }
}

extension Int8: ProtobufDirectPrimitive {
    init?(scalar: ProtobufWireScalar, buffer _: UnsafeRawBufferPointer) {
        guard let value = scalar.integer(Self.self) else { return nil }
        self = value
    }
}

extension Int16: ProtobufDirectPrimitive {
    init?(scalar: ProtobufWireScalar, buffer _: UnsafeRawBufferPointer) {
        guard let value = scalar.integer(Self.self) else { return nil }
        self = value
    }
}

extension Int32: ProtobufDirectPrimitive {
    init?(scalar: ProtobufWireScalar, buffer _: UnsafeRawBufferPointer) {
        guard let value = scalar.integer(Self.self) else { return nil }
        self = value
    }
}

extension Int64: ProtobufDirectPrimitive {
    init?(scalar: ProtobufWireScalar, buffer _: UnsafeRawBufferPointer) {
        guard let value = scalar.integer(Self.self) else { return nil }
        self = value
    }
}

extension UInt: ProtobufDirectPrimitive {
    init?(scalar: ProtobufWireScalar, buffer _: UnsafeRawBufferPointer) {
        guard let value = scalar.integer(Self.self) else { return nil }
        self = value
    }
}

extension UInt8: ProtobufDirectPrimitive {
    init?(scalar: ProtobufWireScalar, buffer _: UnsafeRawBufferPointer) {
        guard let value = scalar.integer(Self.self) else { return nil }
        self = value
    }
}

extension UInt16: ProtobufDirectPrimitive {
    init?(scalar: ProtobufWireScalar, buffer _: UnsafeRawBufferPointer) {
        guard let value = scalar.integer(Self.self) else { return nil }
        self = value
    }
}

extension UInt32: ProtobufDirectPrimitive {
    init?(scalar: ProtobufWireScalar, buffer _: UnsafeRawBufferPointer) {
        guard let value = scalar.integer(Self.self) else { return nil }
        self = value
    }
}

extension UInt64: ProtobufDirectPrimitive {
    init?(scalar: ProtobufWireScalar, buffer _: UnsafeRawBufferPointer) {
        guard let value = scalar.integer(Self.self) else { return nil }
        self = value
    }
}
