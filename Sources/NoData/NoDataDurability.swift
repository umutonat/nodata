/// How far each acknowledged write is pushed toward stable storage.
public enum NoDataDurability: Sendable {
    /// `fsync`: survives an app crash. On Apple platforms the drive may still hold the write in its cache.
    case standard
    /// `F_BARRIERFSYNC`: also orders writes on the device, so a power loss cannot reorder them.
    case barrier
    /// `F_FULLFSYNC`: flushes the drive cache before acknowledging; survives power loss, at a large cost per write.
    case full
}
