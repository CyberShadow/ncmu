module ncmu.linux;

import core.stdc.config : c_long;
import core.sys.posix.dirent : DIR;
import core.sys.posix.sys.stat : stat_t;

// These Linux libc declarations are absent from the pinned druntime.
extern(C) @nogc nothrow
{
    DIR* fdopendir(int fd);
    int openat(int directory, const(char)* path, int flags, ...);
    int fstatat(int directory, const(char)* path, stat_t* stat, int flags);
    int unlinkat(int directory, const(char)* path, int flags);
    c_long syscall(c_long number, ...);
}
