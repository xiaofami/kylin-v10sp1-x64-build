/* Mister Download Manager 兼容层：为 glibc 2.31 补 GLIBC_2.33 的 stat 族符号
 * 以及 __libc_start_main 的旧版入口点。
 * 在 glibc 2.31 中这些函数是 inline 包装的 __xstat/__fxstat/__lxstat/__fxstatat 调用。
 */
#define _GNU_SOURCE
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <fcntl.h>
#include <stdlib.h>
#include <errno.h>

/* glibc 的 _STAT_VER 宏在未包含 bits/stat.h 时不可用；2.31 x86-64 = 1 */
#ifndef _STAT_VER
#define _STAT_VER 1
#endif
extern int __xstat(int, const char *, struct stat *);
extern int __lxstat(int, const char *, struct stat *);
extern int __fxstat(int, int, struct stat *);
extern int __fxstatat(int, int, const char *, struct stat *, int);
extern int __xstat64(int, const char *, struct stat64 *);
extern int __lxstat64(int, const char *, struct stat64 *);
extern int __fxstat64(int, int, struct stat64 *);
extern int __fxstatat64(int, int, const char *, struct stat64 *, int);

int __mdm_stat(const char *path, struct stat *st) { return __xstat(_STAT_VER, path, st); }
int __mdm_lstat(const char *path, struct stat *st) { return __lxstat(_STAT_VER, path, st); }
int __mdm_fstat(int fd, struct stat *st) { return __fxstat(_STAT_VER, fd, st); }
int __mdm_fstatat(int dirfd, const char *path, struct stat *st, int flags) {
    return __fxstatat(_STAT_VER, dirfd, path, st, flags);
}
int __mdm_stat64(const char *path, struct stat64 *st) { return __xstat64(_STAT_VER, path, st); }
int __mdm_lstat64(const char *path, struct stat64 *st) { return __lxstat64(_STAT_VER, path, st); }
int __mdm_fstat64(int fd, struct stat64 *st) { return __fxstat64(_STAT_VER, fd, st); }
int __mdm_fstatat64(int dirfd, const char *path, struct stat64 *st, int flags) {
    return __fxstatat64(_STAT_VER, dirfd, path, st, flags);
}
