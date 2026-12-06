import Foundation
import Darwin

/// 递归为当前用户拥有的目录与普通文件补上属主写权限。
///
/// 用途：Go 模块缓存中解压后的模块是只读的（目录 0555、文件 0444），
/// 删除执行器无法在只读目录内 unlink。调用方必须先确认 `root` 已通过
/// 删除策略校验。遍历使用 `FTS_PHYSICAL`，不跟随符号链接；修改权限使用
/// `AT_SYMLINK_NOFOLLOW`，不会改到链接指向的对象。
enum OwnerWritePermission {
    /// 返回未能补上写权限的条目数（0 表示全部成功）。
    @discardableResult
    static func grant(under root: String) -> Int {
        let cPath = root.withCString { strdup($0) }
        guard let cPath else { return 1 }
        defer { free(cPath) }

        var paths: [UnsafeMutablePointer<CChar>?] = [cPath, nil]
        guard let traversal = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return 1 }
        defer { fts_close(traversal) }

        let uid = getuid()
        var failures = 0
        while let entry = fts_read(traversal) {
            let info = Int32(entry.pointee.fts_info)
            // 目录在前序访问（FTS_D）时修改，保证随后能在其中删除子项。
            guard info == FTS_D || info == FTS_F, let stat = entry.pointee.fts_statp?.pointee else { continue }
            guard stat.st_uid == uid, stat.st_mode & S_IWUSR == 0 else { continue }
            let mode = (stat.st_mode & 0o7777) | S_IWUSR
            if fchmodat(AT_FDCWD, entry.pointee.fts_path, mode, AT_SYMLINK_NOFOLLOW) != 0 {
                failures += 1
            }
        }
        return failures
    }
}
