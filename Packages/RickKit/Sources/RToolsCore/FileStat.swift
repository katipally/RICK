import Darwin
import Foundation

package struct FileStat {
    package let size: Int64, mtime: Double
    package let isDirectory: Bool
    /// A placeholder (iCloud Drive, File Providers): listing a folder like this, or reading a file, downloads it.
    package var isDataless = false

    /// Symlinks and special files are nil: search lists real files and folders only.
    package static func lstat(_ path: String) -> FileStat? {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else { return nil }
        let kind = st.st_mode & S_IFMT
        guard kind == S_IFREG || kind == S_IFDIR else { return nil }
        return FileStat(size: Int64(st.st_size),
                        mtime: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9, isDirectory: kind == S_IFDIR,
                        isDataless: st.st_flags & UInt32(SF_DATALESS) != 0)
    }
}
