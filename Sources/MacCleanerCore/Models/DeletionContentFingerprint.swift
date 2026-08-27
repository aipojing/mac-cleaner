/// 删除执行前用于检测目标内容原地变化的快照。
public struct DeletionContentFingerprint: Sendable, Equatable {
    public let modificationNanoseconds: Int64
    public let logicalSize: Int64

    public init(modificationNanoseconds: Int64, logicalSize: Int64) {
        self.modificationNanoseconds = modificationNanoseconds
        self.logicalSize = logicalSize
    }
}
