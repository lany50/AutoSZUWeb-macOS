#pragma once

#include <filesystem>
#include <sys/stat.h>

namespace Settings
{
    // Both the resident and manual CLI must retire a saved login when its config changes.
    struct FileRevision
    {
        ino_t inode = 0;
        off_t size = 0;
        timespec modified{};
        explicit FileRevision(const std::filesystem::path& path)
        {
            struct stat info{};
            if (lstat(path.c_str(), &info) == 0)
            {
                inode = info.st_ino;
                size = info.st_size;
                modified = info.st_mtimespec;
            }
        }
        bool Matches(const std::filesystem::path& path) const
        {
            const FileRevision current(path);
            return inode == current.inode && size == current.size &&
                modified.tv_sec == current.modified.tv_sec && modified.tv_nsec == current.modified.tv_nsec;
        }
    };
}
