import Foundation

nonisolated extension FileHandle {
    /// The next bytes, `count` at most; nil or empty at the end of the file. Foundation hands each
    /// chunk over autoreleased, and a loop never gets back to where that pool is drained: without a
    /// pool of its own, reading a large file to its end kept all of it in memory (#38).
    func nextChunk(_ count: Int) throws -> Data? {
        try autoreleasepool { try read(upToCount: count) }
    }
}
