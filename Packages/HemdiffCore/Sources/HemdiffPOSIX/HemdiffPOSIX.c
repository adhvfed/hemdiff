#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "HemdiffPOSIX.h"
#include <sys/stat.h>
#include <sys/file.h>
#include <sys/wait.h>
#include <fcntl.h>
#include <dirent.h>
#include <unistd.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <spawn.h>
#include <poll.h>
#include <time.h>
#include <signal.h>
#include <pthread.h>
#include <limits.h>

#ifdef __APPLE__
#include <sys/attr.h>
#include <sys/vnode.h>
#endif

#ifdef __linux__
#include "LinuxStatx.h"
#include <sys/syscall.h>
#include <sys/sysmacros.h>
#endif

extern char **environ;

static void convert(struct stat value, hmd_stat *out) {
    memset(out, 0, sizeof(*out));
    out->device = value.st_dev;
    out->mount_id = value.st_dev;
    out->inode = value.st_ino;
    out->size = value.st_size;
    out->blocks = value.st_blocks;
    out->mode = value.st_mode;
    out->uid = value.st_uid;
    out->links = value.st_nlink;
#ifdef __APPLE__
    out->mtime_sec = value.st_mtimespec.tv_sec;
    out->mtime_nsec = value.st_mtimespec.tv_nsec;
    out->ctime_sec = value.st_ctimespec.tv_sec;
    out->ctime_nsec = value.st_ctimespec.tv_nsec;
#else
    out->mtime_sec = value.st_mtim.tv_sec;
    out->mtime_nsec = value.st_mtim.tv_nsec;
    out->ctime_sec = value.st_ctim.tv_sec;
    out->ctime_nsec = value.st_ctim.tv_nsec;
#endif
}

// Linux mount IDs distinguish bind mounts even when st_dev is identical.
// Read all fields in one statx operation; older kernels fail closed.
#ifdef __linux__
static int inspect_at(int fd, const char *name, int flags, hmd_stat *out) {
    hmd_kernel_statx value;
    memset(&value, 0, sizeof(value));
    if (syscall(SYS_statx, fd, name, flags, STATX_BASIC_STATS | STATX_MNT_ID, &value)) return -1;
    if ((value.stx_mask & (STATX_BASIC_STATS | STATX_MNT_ID)) != (STATX_BASIC_STATS | STATX_MNT_ID)) {
        errno = ENOTSUP;
        return -1;
    }
    memset(out, 0, sizeof(*out));
    out->device = makedev(value.stx_dev_major, value.stx_dev_minor);
    out->mount_id = value.stx_mnt_id;
    out->inode = value.stx_ino;
    out->size = value.stx_size;
    out->blocks = value.stx_blocks;
    out->mode = value.stx_mode;
    out->uid = value.stx_uid;
    out->links = value.stx_nlink;
    out->mtime_sec = value.stx_mtime.tv_sec;
    out->mtime_nsec = value.stx_mtime.tv_nsec;
    out->ctime_sec = value.stx_ctime.tv_sec;
    out->ctime_nsec = value.stx_ctime.tv_nsec;
    return 0;
}
#endif
int hmd_stat_fd(int fd, hmd_stat *out) {
#ifdef __linux__
    return inspect_at(fd, "", AT_EMPTY_PATH | AT_SYMLINK_NOFOLLOW, out);
#else
    struct stat value;
    if (fstat(fd, &value)) return -1;
    convert(value, out);
    return 0;
#endif
}

int hmd_stat_child(int fd, const char *name, hmd_stat *out) {
#ifdef __linux__
    return inspect_at(fd, name, AT_SYMLINK_NOFOLLOW, out);
#else
    struct stat value;
    if (fstatat(fd, name, &value, AT_SYMLINK_NOFOLLOW)) return -1;
    convert(value, out);
    return 0;
#endif
}

int hmd_open_child(int fd, const char *name) {
    return openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
}

int hmd_open_regular(int parent, const char *name) {
    int fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return -1;
    struct stat value;
    if (fstat(fd, &value) || !S_ISREG(value.st_mode)) {
        close(fd); errno = EPERM; return -1;
    }
    return fd;
}

// Walk each ancestor independently. O_NOFOLLOW on the final component alone is insufficient.
static int walk(const char *path, int create) {
    if (path[0] != '/') { errno = EINVAL; return -1; }
    int fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) return -1;
    char *copy = strdup(path);
    if (!copy) { close(fd); return -1; }
    char *save = NULL;
    char *component = strtok_r(copy, "/", &save);
    while (component) {
        if (!strcmp(component, ".") || !strcmp(component, "..")) {
            close(fd); free(copy); errno = EINVAL; return -1;
        }
        if (create && mkdirat(fd, component, 0700) && errno != EEXIST) {
            close(fd); free(copy); return -1;
        }
        int next = hmd_open_child(fd, component);
        close(fd);
        if (next < 0) { free(copy); return -1; }
        fd = next;
        component = strtok_r(NULL, "/", &save);
    }
    free(copy);
    return fd;
}

int hmd_open_directory(const char *path) { return walk(path, 0); }

int hmd_private_directory(const char *path) {
    int fd = walk(path, 1);
    if (fd < 0) return -1;
    struct stat value;
    if (fstat(fd, &value) || value.st_uid != getuid() || (value.st_mode & 0777) != 0700) {
        close(fd); errno = EPERM; return -1;
    }
    return fd;
}

char *hmd_names(int fd, size_t *length) {
    // dup(fd) shares its directory offset; openat(".") creates an independent enumeration.
    int copy = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (copy < 0) return NULL;
    DIR *directory = fdopendir(copy);
    if (!directory) { close(copy); return NULL; }
    size_t used = 0, capacity = 1024;
    char *bytes = malloc(capacity);
    if (!bytes) { closedir(directory); return NULL; }
    struct dirent *entry;
    errno = 0;
    while ((entry = readdir(directory))) {
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
        size_t count = strlen(entry->d_name) + 1;
        if (used + count > capacity) {
            capacity = (used + count) * 2;
            char *expanded = realloc(bytes, capacity);
            if (!expanded) { free(bytes); closedir(directory); errno = ENOMEM; return NULL; }
            bytes = expanded;
        }
        memcpy(bytes + used, entry->d_name, count);
        used += count;
        errno = 0;
    }
    int error = errno;
    closedir(directory);
    if (error) { free(bytes); errno = error; return NULL; }
    *length = used;
    return bytes;
}

int hmd_unlink(int fd, const char *name, int directory) {
    return unlinkat(fd, name, directory ? AT_REMOVEDIR : 0);
}
int hmd_close(int fd) { return close(fd); }
void hmd_free(void *pointer) { free(pointer); }

static int secure(int fd) {
    struct stat value;
    return fstat(fd, &value) == 0 && S_ISREG(value.st_mode) && value.st_uid == getuid() &&
        (value.st_mode & 0777) == 0600 && value.st_nlink == 1;
}

int hmd_lock(int directory) {
    int fd = openat(directory, "lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) return -1;
    if (!secure(fd) || flock(fd, LOCK_EX | LOCK_NB)) {
        close(fd); errno = EBUSY; return -1;
    }
    return fd;
}

static int random_nonce(uint64_t *value) {
#ifdef __APPLE__
    arc4random_buf(value, sizeof(*value));
    return 0;
#else
    size_t offset = 0;
    while (offset < sizeof(*value)) {
        ssize_t count = syscall(SYS_getrandom, (char *)value + offset, sizeof(*value) - offset, 0);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return -1;
        offset += (size_t)count;
    }
    return 0;
#endif
}

int hmd_write(int directory, const char *name, const void *data, size_t length) {
    char temporary[96];
    uint64_t nonce;
    if (random_nonce(&nonce)) return -1;
    snprintf(temporary, sizeof(temporary), ".write-%d-%llu", getpid(), (unsigned long long)nonce);
    int fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) return -1;
    size_t written = 0;
    while (written < length) {
        ssize_t count = write(fd, (const char *)data + written, length - written);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) { close(fd); unlinkat(directory, temporary, 0); return -1; }
        written += count;
    }
    int result = fsync(fd);
    close(fd);
    if (!result) result = renameat(directory, temporary, directory, name);
    if (!result) result = fsync(directory);
    if (result) unlinkat(directory, temporary, 0);
    return result;
}

char *hmd_read(int directory, const char *name, size_t *length, size_t limit) {
    int fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return NULL;
    struct stat value;
    if (!secure(fd) || fstat(fd, &value) || value.st_size < 0 || (uint64_t)value.st_size > limit) {
        close(fd); errno = EPERM; return NULL;
    }
    size_t count = value.st_size;
    char *bytes = malloc(count + 1);
    if (!bytes) { close(fd); return NULL; }
    size_t used = 0;
    while (used < count) {
        ssize_t readCount = read(fd, bytes + used, count - used);
        if (readCount < 0 && errno == EINTR) continue;
        if (readCount <= 0) { free(bytes); close(fd); errno = EIO; return NULL; }
        used += readCount;
    }
    close(fd);
    bytes[count] = 0;
    *length = count;
    return bytes;
}

int hmd_exists(int directory, const char *name) {
    struct stat value;
    return fstatat(directory, name, &value, AT_SYMLINK_NOFOLLOW) == 0;
}
uint32_t hmd_uid(void) { return getuid(); }
int64_t hmd_load_i64(const int64_t *value) { return __atomic_load_n(value, __ATOMIC_RELAXED); }
int hmd_pid(void) { return getpid(); }

// Only bounded regular marker files are read. Never follow a replaced marker link.
char *hmd_read_evidence(int directory, const char *name, size_t *length, size_t limit) {
    int fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return NULL;
    struct stat before, after;
    if (fstat(fd, &before) || !S_ISREG(before.st_mode) || before.st_size < 0 ||
        (uint64_t)before.st_size > limit) {
        close(fd);
        errno = EPERM;
        return NULL;
    }
    size_t count = before.st_size;
    char *bytes = malloc(count + 1);
    if (!bytes) { close(fd); return NULL; }
    size_t used = 0;
    while (used < count) {
        ssize_t n = read(fd, bytes + used, count - used);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { free(bytes); close(fd); errno = EIO; return NULL; }
        used += n;
    }
    int result = fstat(fd, &after);
    close(fd);
    hmd_stat a, b;
    convert(before, &a);
    convert(after, &b);
    if (result || a.size != b.size || a.mtime_sec != b.mtime_sec ||
        a.mtime_nsec != b.mtime_nsec || a.ctime_sec != b.ctime_sec || a.ctime_nsec != b.ctime_nsec) {
        free(bytes); errno = EBUSY; return NULL;
    }
    bytes[count] = 0;
    *length = count;
    return bytes;
}

int hmd_run(const char *const *argv, char **output, size_t *length,
            int seconds, size_t limit, int (*cancelled)(void *), void *context) {
    int descriptors[2];
    if (pipe(descriptors)) return -1;
    fcntl(descriptors[0], F_SETFD, FD_CLOEXEC);
    fcntl(descriptors[1], F_SETFD, FD_CLOEXEC);
    fcntl(descriptors[0], F_SETFL, O_NONBLOCK);
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions, descriptors[1], STDOUT_FILENO);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addclose(&actions, descriptors[0]);
    posix_spawn_file_actions_addclose(&actions, descriptors[1]);
    posix_spawnattr_t attributes;
    posix_spawnattr_init(&attributes);
    posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETPGROUP);
    posix_spawnattr_setpgroup(&attributes, 0);

    // The caller's repository overrides must not substitute an index/worktree/config.
    size_t envCount = 0;
    while (environ[envCount]) envCount++;
    char **environment = calloc(envCount + 1, sizeof(char *));
    if (!environment) {
        posix_spawnattr_destroy(&attributes);
        posix_spawn_file_actions_destroy(&actions);
        close(descriptors[0]);
        close(descriptors[1]);
        errno = ENOMEM;
        return -1;
    }
    size_t kept = 0;
    for (size_t i = 0; i < envCount; i++) {
        if (!strncmp(environ[i], "GIT_", 4) || !strncmp(environ[i], "LD_", 3) ||
            !strncmp(environ[i], "DYLD_", 5)) continue;
        environment[kept++] = environ[i];
    }
    pid_t pid;
    int error = posix_spawn(&pid, argv[0], &actions, &attributes, (char *const *)argv, environment);
    free(environment);
    posix_spawnattr_destroy(&attributes);
    posix_spawn_file_actions_destroy(&actions);
    close(descriptors[1]);
    if (error) { close(descriptors[0]); errno = error; return -1; }

    size_t used = 0;
    char *bytes = malloc(limit + 1);
    if (!bytes) { close(descriptors[0]); kill(-pid, SIGKILL); while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {} return -1; }
    struct timespec start, now;
    clock_gettime(CLOCK_MONOTONIC, &start);
    int failed = 0, eof = 0, reaped = 0, status = 0;
    while (!eof || !reaped) {
        clock_gettime(CLOCK_MONOTONIC, &now);
        if ((cancelled && cancelled(context)) || now.tv_sec - start.tv_sec >= seconds) {
            failed = 1;
            break;
        }
        if (!reaped) {
            pid_t result = waitpid(pid, &status, WNOHANG);
            if (result == pid) reaped = 1;
            else if (result < 0 && errno != EINTR) { failed = 1; break; }
        }
        struct pollfd ready = { descriptors[0], POLLIN | POLLHUP, 0 };
        int result = poll(eof ? NULL : &ready, eof ? 0 : 1, 100);
        if (result < 0 && errno == EINTR) continue;
        if (result < 0) { failed = 1; break; }
        if (!result || eof) continue;
        ssize_t count = read(descriptors[0], bytes + used, limit - used);
        if (count == 0) eof = 1;
        else if (count < 0 && errno != EAGAIN && errno != EINTR) { failed = 1; break; }
        else if (count > 0) {
            used += count;
            if (used >= limit) { failed = 1; break; }
        }
    }
    close(descriptors[0]);
    // Signal only while the pid is still ours; a reaped pid can already name another group.
    if (failed && !reaped) kill(-pid, SIGKILL);
    if (!reaped) while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    if (failed) { free(bytes); errno = ETIMEDOUT; return -1; }
    bytes[used] = 0;
    *output = bytes;
    *length = used;
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128;
}

int hmd_machine_id(char *output, size_t capacity) {
#ifdef __APPLE__
    unsigned char identifier[16];
    struct timespec timeout = { 5, 0 };
    if (capacity < 33 || gethostuuid(identifier, &timeout)) return -1;
    for (size_t index = 0; index < 16; index++) snprintf(output + index * 2, 3, "%02x", identifier[index]);
    return 0;
#else
    int fd = open("/etc/machine-id", O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return -1;
    ssize_t count = read(fd, output, capacity - 1);
    close(fd);
    if (count < 32) return -1;
    output[count] = 0;
    return 0;
#endif
}

static inline int64_t add_clamped_i64(int64_t a, int64_t b) {
    if (b <= 0) return a;
    if (a > INT64_MAX - b) return INT64_MAX;
    return a + b;
}

static inline int64_t stat_alloc_bytes(const struct stat *st) {
    if (st->st_blocks <= 0) return 0;
    uint64_t blocks = (uint64_t)st->st_blocks;
    uint64_t cap = (uint64_t)INT64_MAX / 512ULL;
    return (int64_t)(blocks > cap ? cap : blocks) * 512LL;
}

static inline uint8_t mode_to_obj_type(mode_t mode) {
    if (S_ISREG(mode)) return HMD_OBJ_REG;
    if (S_ISDIR(mode)) return HMD_OBJ_DIR;
    if (S_ISLNK(mode)) return HMD_OBJ_LNK;
    return HMD_OBJ_OTHER;
}

int hmd_has_symlink_in_path(const char *path) {
    if (!path || path[0] != '/') return 0;
    size_t len = strlen(path);
    while (len > 1 && path[len - 1] == '/') len--;
    if (len <= 1) return 0;

    char stack_buf[4096];
    char *buf = (len + 1 <= sizeof(stack_buf)) ? stack_buf : (char *)malloc(len + 1);
    if (!buf) return 1;
    memcpy(buf, path, len);
    buf[len] = '\0';

    int found_disallowed = 0;
    size_t cur = len;
    while (cur > 1) {
        struct stat st;
        if (lstat(buf, &st) == 0 && S_ISLNK(st.st_mode)) {
#ifdef __APPLE__
            char target[PATH_MAX + 1];
            ssize_t n = readlink(buf, target, PATH_MAX);
            if (n < 0) { found_disallowed = 1; break; }
            target[n] = '\0';
            int allowed = 0;
            if ((!strcmp(buf, "/tmp") && (!strcmp(target, "/private/tmp") || !strcmp(target, "private/tmp"))) ||
                (!strcmp(buf, "/var") && (!strcmp(target, "/private/var") || !strcmp(target, "private/var"))) ||
                (!strcmp(buf, "/etc") && (!strcmp(target, "/private/etc") || !strcmp(target, "private/etc")))) {
                allowed = 1;
            }
            if (!allowed) { found_disallowed = 1; break; }
#else
            found_disallowed = 1;
            break;
#endif
        }
        while (cur > 0 && buf[cur - 1] != '/') cur--;
        while (cur > 1 && buf[cur - 1] == '/') cur--;
        buf[cur] = '\0';
    }

    if (buf != stack_buf) free(buf);
    return found_disallowed;
}

// --- Hardlink deduplication set for tree sizing ---

typedef struct {
    uint64_t dev;
    uint64_t ino;
} hmd_inode_key;

typedef struct {
    hmd_inode_key *slots;
    uint8_t *used;
    size_t capacity;
    size_t count;
    pthread_mutex_t lock;
} hmd_inode_set;

static inline uint64_t hash_inode(uint64_t dev, uint64_t ino) {
    uint64_t x = ino ^ (dev * 0x9e3779b97f4a7c15ULL);
    x ^= x >> 30;
    x *= 0xbf58476d1ce4e5b9ULL;
    x ^= x >> 27;
    x *= 0x94d049bb133111ebULL;
    x ^= x >> 31;
    return x;
}

static void inode_set_init(hmd_inode_set *set) {
    memset(set, 0, sizeof(*set));
    pthread_mutex_init(&set->lock, NULL);
}

static void inode_set_destroy(hmd_inode_set *set) {
    free(set->slots);
    free(set->used);
    pthread_mutex_destroy(&set->lock);
}

static int inode_set_grow(hmd_inode_set *set) {
    size_t new_cap = set->capacity ? set->capacity * 2 : 1024;
    hmd_inode_key *new_slots = (hmd_inode_key *)calloc(new_cap, sizeof(hmd_inode_key));
    uint8_t *new_used = (uint8_t *)calloc(new_cap, 1);
    if (!new_slots || !new_used) {
        free(new_slots);
        free(new_used);
        return -1;
    }
    size_t mask = new_cap - 1;
    for (size_t i = 0; i < set->capacity; i++) {
        if (!set->used[i]) continue;
        size_t idx = (size_t)hash_inode(set->slots[i].dev, set->slots[i].ino) & mask;
        while (new_used[idx]) idx = (idx + 1) & mask;
        new_used[idx] = 1;
        new_slots[idx] = set->slots[i];
    }
    free(set->slots);
    free(set->used);
    set->slots = new_slots;
    set->used = new_used;
    set->capacity = new_cap;
    return 0;
}

// Returns 1 if newly inserted (first visit), 0 if already seen.
static int inode_set_insert(hmd_inode_set *set, uint64_t dev, uint64_t ino) {
    pthread_mutex_lock(&set->lock);
    if (set->count * 10 >= set->capacity * 7) {
        if (inode_set_grow(set) != 0) {
            pthread_mutex_unlock(&set->lock);
            return 1; // On OOM, count bytes rather than silently underreporting.
        }
    }
    size_t mask = set->capacity - 1;
    size_t idx = (size_t)hash_inode(dev, ino) & mask;
    while (set->used[idx]) {
        if (set->slots[idx].dev == dev && set->slots[idx].ino == ino) {
            pthread_mutex_unlock(&set->lock);
            return 0;
        }
        idx = (idx + 1) & mask;
    }
    set->used[idx] = 1;
    set->slots[idx].dev = dev;
    set->slots[idx].ino = ino;
    set->count++;
    pthread_mutex_unlock(&set->lock);
    return 1;
}

// --- Concurrent tree sizer (hmd_measure_tree) ---

#define HMD_MEASURE_MAX_DEPTH 256

typedef struct {
    char *path;
    size_t len;
    int depth;
} hmd_dir_job;

typedef struct {
    hmd_dir_job *items;
    size_t count;
    size_t capacity;
} hmd_job_vec;

static int job_vec_push(hmd_job_vec *vec, const char *parent, size_t parent_len,
                        const char *name, size_t name_len, int depth) {
    if (vec->count == vec->capacity) {
        size_t next = vec->capacity ? vec->capacity * 2 : 64;
        hmd_dir_job *grown = (hmd_dir_job *)realloc(vec->items, next * sizeof(hmd_dir_job));
        if (!grown) return -1;
        vec->items = grown;
        vec->capacity = next;
    }
    int need_slash = (parent_len > 0 && parent[parent_len - 1] != '/') ? 1 : 0;
    size_t total = parent_len + (size_t)need_slash + name_len;
    char *full = (char *)malloc(total + 1);
    if (!full) return -1;
    memcpy(full, parent, parent_len);
    if (need_slash) full[parent_len] = '/';
    memcpy(full + parent_len + need_slash, name, name_len);
    full[total] = '\0';
    vec->items[vec->count].path = full;
    vec->items[vec->count].len = total;
    vec->items[vec->count].depth = depth;
    vec->count++;
    return 0;
}

static void job_vec_free_all(hmd_job_vec *vec) {
    for (size_t i = 0; i < vec->count; i++) free(vec->items[i].path);
    free(vec->items);
    vec->items = NULL;
    vec->count = 0;
    vec->capacity = 0;
}

typedef struct {
    uint64_t root_dev;
    int (*cancelled)(void *);
    void *cancel_ctx;
    hmd_inode_set inodes;
    pthread_mutex_t queue_lock;
    pthread_cond_t queue_cond;
    hmd_job_vec queue;
    int active_workers;
    int aborted;
    hmd_measure_result total;
} hmd_measure_state;

static int measure_is_cancelled(hmd_measure_state *st) {
    if (__atomic_load_n(&st->aborted, __ATOMIC_RELAXED)) return 1;
    if (st->cancelled && st->cancelled(st->cancel_ctx)) {
        __atomic_store_n(&st->aborted, 1, __ATOMIC_RELAXED);
        return 1;
    }
    return 0;
}

static void measure_note_mtime(hmd_measure_result *local, int64_t seconds) {
    if (seconds > local->newest_mtime) local->newest_mtime = seconds;
}

static int64_t stat_mtime_sec(const struct stat *info) {
#ifdef __APPLE__
    return (int64_t)info->st_mtimespec.tv_sec;
#else
    return (int64_t)info->st_mtim.tv_sec;
#endif
}

static int measure_dir_posix(int dirfd, const char *dir_path, size_t dir_len, int depth,
                             hmd_measure_state *st, hmd_measure_result *local, hmd_job_vec *children) {
    DIR *dir = fdopendir(dirfd);
    if (!dir) {
        close(dirfd);
        local->errors++;
        return 0;
    }
    struct dirent *entry;
    size_t step = 0;
    errno = 0;
    while ((entry = readdir(dir))) {
        if ((++step & 127) == 0 && measure_is_cancelled(st)) {
            closedir(dir);
            return -2;
        }
        const char *name = entry->d_name;
        if (name[0] == '.' && (name[1] == '\0' || (name[1] == '.' && name[2] == '\0'))) continue;
        struct stat info;
        if (fstatat(dirfd, name, &info, AT_SYMLINK_NOFOLLOW) != 0) {
            local->errors++;
            errno = 0;
            continue;
        }
        if ((uint64_t)info.st_dev != st->root_dev) { errno = 0; continue; }
        measure_note_mtime(local, stat_mtime_sec(&info));
        if (S_ISDIR(info.st_mode)) {
            local->directories++;
            if (depth + 1 > HMD_MEASURE_MAX_DEPTH) {
                local->errors++;
            } else if (job_vec_push(children, dir_path, dir_len, name, strlen(name), depth + 1) != 0) {
                local->errors++;
            }
        } else if (S_ISREG(info.st_mode)) {
            local->files++;
            if (info.st_nlink <= 1 || inode_set_insert(&st->inodes, (uint64_t)info.st_dev, (uint64_t)info.st_ino)) {
                local->bytes = add_clamped_i64(local->bytes, stat_alloc_bytes(&info));
            }
        }
        errno = 0;
    }
    if (errno != 0) local->errors++;
    closedir(dir);
    return 0;
}

#ifdef __APPLE__
static int measure_dir_bulk(int dirfd, const char *dir_path, size_t dir_len, int depth,
                            hmd_measure_state *st, hmd_measure_result *local, hmd_job_vec *children) {
    struct attrlist al;
    memset(&al, 0, sizeof(al));
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_ERROR | ATTR_CMN_NAME |
                    ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME | ATTR_CMN_FILEID;
    al.fileattr = ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE;

    char buf[65536];
    for (;;) {
        if (measure_is_cancelled(st)) {
            close(dirfd);
            return -2;
        }
        int count = getattrlistbulk(dirfd, &al, buf, sizeof(buf), 0);
        if (count == 0) {
            close(dirfd);
            return 0;
        }
        if (count < 0) {
            if (errno == EINTR) continue;
            if (errno == ENOTSUP || errno == EINVAL) {
                (void)lseek(dirfd, 0, SEEK_SET);
                return measure_dir_posix(dirfd, dir_path, dir_len, depth, st, local, children);
            }
            close(dirfd);
            local->errors++;
            return 0;
        }

        char *p = buf;
        char *buf_end = buf + sizeof(buf);
        for (int i = 0; i < count; i++) {
            if (p + sizeof(uint32_t) > buf_end) break;
            uint32_t entry_len;
            memcpy(&entry_len, p, sizeof(uint32_t));
            if (entry_len < sizeof(uint32_t) + sizeof(attribute_set_t) || p + entry_len > buf_end) break;
            char *entry_end = p + entry_len;
            char *cur = p + sizeof(uint32_t);
            p = entry_end;

            attribute_set_t ret;
            memcpy(&ret, cur, sizeof(attribute_set_t));
            cur += sizeof(attribute_set_t);

            uint32_t entry_err = 0;
            if (ret.commonattr & ATTR_CMN_ERROR) {
                if (cur + sizeof(uint32_t) > entry_end) continue;
                memcpy(&entry_err, cur, sizeof(uint32_t));
                cur += sizeof(uint32_t);
                if (entry_err != 0) { local->errors++; continue; }
            }

            const char *name = NULL;
            size_t name_len = 0;
            if (ret.commonattr & ATTR_CMN_NAME) {
                if (cur + sizeof(attrreference_t) > entry_end) continue;
                attrreference_t ref;
                memcpy(&ref, cur, sizeof(attrreference_t));
                char *name_ptr = cur + ref.attr_dataoffset;
                cur += sizeof(attrreference_t);
                if (name_ptr >= entry_end || ref.attr_length == 0 || name_ptr + ref.attr_length > entry_end) continue;
                name = name_ptr;
                name_len = strnlen(name, ref.attr_length);
            }
            if (!name || name_len == 0) continue;
            if (name[0] == '.' && (name_len == 1 || (name_len == 2 && name[1] == '.'))) continue;

            dev_t dev = 0;
            fsobj_type_t objtype = VNON;
            struct timespec modified = {0, 0};
            uint64_t fileid = 0;
            uint32_t links = 1;
            off_t allocsz = 0;

            if (ret.commonattr & ATTR_CMN_DEVID) {
                if (cur + sizeof(dev_t) > entry_end) continue;
                memcpy(&dev, cur, sizeof(dev_t));
                cur += sizeof(dev_t);
            }
            if (ret.commonattr & ATTR_CMN_OBJTYPE) {
                if (cur + sizeof(fsobj_type_t) > entry_end) continue;
                memcpy(&objtype, cur, sizeof(fsobj_type_t));
                cur += sizeof(fsobj_type_t);
            }
            if (ret.commonattr & ATTR_CMN_MODTIME) {
                if (cur + sizeof(struct timespec) > entry_end) continue;
                memcpy(&modified, cur, sizeof(struct timespec));
                cur += sizeof(struct timespec);
            }
            if (ret.commonattr & ATTR_CMN_FILEID) {
                if (cur + sizeof(uint64_t) > entry_end) continue;
                memcpy(&fileid, cur, sizeof(uint64_t));
                cur += sizeof(uint64_t);
            }
            if (ret.fileattr & ATTR_FILE_LINKCOUNT) {
                if (cur + sizeof(uint32_t) > entry_end) continue;
                memcpy(&links, cur, sizeof(uint32_t));
                cur += sizeof(uint32_t);
            }
            if (ret.fileattr & ATTR_FILE_ALLOCSIZE) {
                if (cur + sizeof(off_t) > entry_end) continue;
                memcpy(&allocsz, cur, sizeof(off_t));
                cur += sizeof(off_t);
            }

            int need_stat = !(ret.commonattr & ATTR_CMN_DEVID) ||
                            !(ret.commonattr & ATTR_CMN_OBJTYPE) ||
                            (objtype == VREG && (!(ret.fileattr & ATTR_FILE_ALLOCSIZE) ||
                                                 !(ret.commonattr & ATTR_CMN_FILEID)));
            uint8_t kind = HMD_OBJ_OTHER;
            uint64_t entry_dev = (uint64_t)dev;
            uint64_t entry_ino = fileid;
            int64_t entry_alloc = allocsz > 0 ? (int64_t)allocsz : 0;
            uint32_t entry_links = links;

            if (need_stat) {
                struct stat info;
                if (fstatat(dirfd, name, &info, AT_SYMLINK_NOFOLLOW) != 0) {
                    local->errors++;
                    continue;
                }
                entry_dev = (uint64_t)info.st_dev;
                entry_ino = (uint64_t)info.st_ino;
                entry_links = (uint32_t)info.st_nlink;
                entry_alloc = stat_alloc_bytes(&info);
                kind = mode_to_obj_type(info.st_mode);
                modified.tv_sec = (time_t)stat_mtime_sec(&info);
            } else {
                if (objtype == VREG) kind = HMD_OBJ_REG;
                else if (objtype == VDIR) kind = HMD_OBJ_DIR;
                else if (objtype == VLNK) kind = HMD_OBJ_LNK;
            }

            if (entry_dev != st->root_dev) continue;
            measure_note_mtime(local, (int64_t)modified.tv_sec);
            if (kind == HMD_OBJ_DIR) {
                local->directories++;
                if (depth + 1 > HMD_MEASURE_MAX_DEPTH) {
                    local->errors++;
                } else if (job_vec_push(children, dir_path, dir_len, name, name_len, depth + 1) != 0) {
                    local->errors++;
                }
            } else if (kind == HMD_OBJ_REG) {
                local->files++;
                if (entry_links <= 1 || inode_set_insert(&st->inodes, entry_dev, entry_ino)) {
                    local->bytes = add_clamped_i64(local->bytes, entry_alloc);
                }
            }
        }
    }
}
#endif

static int measure_open_and_scan(const char *path, size_t len, int depth,
                                 hmd_measure_state *st, hmd_measure_result *local, hmd_job_vec *children) {
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        local->errors++;
        return 0;
    }
    struct stat info;
    if (fstat(fd, &info) != 0) {
        close(fd);
        local->errors++;
        return 0;
    }
    if ((uint64_t)info.st_dev != st->root_dev) {
        close(fd);
        return 0;
    }
#ifdef __APPLE__
    return measure_dir_bulk(fd, path, len, depth, st, local, children);
#else
    return measure_dir_posix(fd, path, len, depth, st, local, children);
#endif
}

static void *measure_worker_main(void *arg) {
    hmd_measure_state *st = (hmd_measure_state *)arg;
    hmd_measure_result local = {0, 0, 0, 0, 0};
    hmd_job_vec children = {NULL, 0, 0};

    for (;;) {
        hmd_dir_job job;
        pthread_mutex_lock(&st->queue_lock);
        while (st->queue.count == 0 && !__atomic_load_n(&st->aborted, __ATOMIC_RELAXED)) {
            if (st->active_workers == 0) {
                pthread_cond_broadcast(&st->queue_cond);
                pthread_mutex_unlock(&st->queue_lock);
                goto finish;
            }
            pthread_cond_wait(&st->queue_cond, &st->queue_lock);
        }
        if (__atomic_load_n(&st->aborted, __ATOMIC_RELAXED)) {
            pthread_cond_broadcast(&st->queue_cond);
            pthread_mutex_unlock(&st->queue_lock);
            goto finish;
        }
        job = st->queue.items[--st->queue.count];
        st->active_workers++;
        pthread_mutex_unlock(&st->queue_lock);

        children.count = 0;
        int rc = measure_open_and_scan(job.path, job.len, job.depth, st, &local, &children);
        free(job.path);

        pthread_mutex_lock(&st->queue_lock);
        st->active_workers--;
        if (rc == -2 || __atomic_load_n(&st->aborted, __ATOMIC_RELAXED)) {
            __atomic_store_n(&st->aborted, 1, __ATOMIC_RELAXED);
            for (size_t i = 0; i < children.count; i++) free(children.items[i].path);
            children.count = 0;
            pthread_cond_broadcast(&st->queue_cond);
            pthread_mutex_unlock(&st->queue_lock);
            goto finish;
        }
        if (children.count > 0) {
            if (st->queue.count + children.count > st->queue.capacity) {
                size_t next = st->queue.capacity ? st->queue.capacity : 64;
                while (next < st->queue.count + children.count) next *= 2;
                hmd_dir_job *grown = (hmd_dir_job *)realloc(st->queue.items, next * sizeof(hmd_dir_job));
                if (grown) {
                    st->queue.items = grown;
                    st->queue.capacity = next;
                } else {
                    for (size_t i = 0; i < children.count; i++) free(children.items[i].path);
                    local.errors += (int64_t)children.count;
                    children.count = 0;
                }
            }
            if (children.count > 0) {
                memcpy(st->queue.items + st->queue.count, children.items, children.count * sizeof(hmd_dir_job));
                st->queue.count += children.count;
                children.count = 0;
                pthread_cond_broadcast(&st->queue_cond);
            }
        } else if (st->queue.count == 0 && st->active_workers == 0) {
            pthread_cond_broadcast(&st->queue_cond);
        }
        pthread_mutex_unlock(&st->queue_lock);
    }

finish:
    free(children.items);
    pthread_mutex_lock(&st->queue_lock);
    st->total.bytes = add_clamped_i64(st->total.bytes, local.bytes);
    st->total.files += local.files;
    st->total.directories += local.directories;
    st->total.errors += local.errors;
    measure_note_mtime(&st->total, local.newest_mtime);
    pthread_mutex_unlock(&st->queue_lock);
    return NULL;
}

int hmd_measure_tree(const char *root_path, int max_threads,
                     int (*cancelled)(void *), void *context,
                     hmd_measure_result *out) {
    if (!root_path || !out) { errno = EINVAL; return -1; }
    memset(out, 0, sizeof(*out));
    if (cancelled && cancelled(context)) { errno = ECANCELED; return -2; }

    int root_fd = open(root_path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (root_fd < 0) return -1;
    struct stat root_stat;
    if (fstat(root_fd, &root_stat) != 0 || !S_ISDIR(root_stat.st_mode)) {
        int saved = errno;
        close(root_fd);
        errno = saved ? saved : ENOTDIR;
        return -1;
    }

    hmd_measure_state st;
    memset(&st, 0, sizeof(st));
    st.root_dev = (uint64_t)root_stat.st_dev;
    st.cancelled = cancelled;
    st.cancel_ctx = context;
    inode_set_init(&st.inodes);
    pthread_mutex_init(&st.queue_lock, NULL);
    pthread_cond_init(&st.queue_cond, NULL);

    hmd_measure_result root_local = {0, 0, 1, 0, 0};
    size_t root_len = strlen(root_path);
#ifdef __APPLE__
    int rc = measure_dir_bulk(root_fd, root_path, root_len, 0, &st, &root_local, &st.queue);
#else
    int rc = measure_dir_posix(root_fd, root_path, root_len, 0, &st, &root_local, &st.queue);
#endif
    st.total = root_local;

    if (rc == 0 && st.queue.count > 0 && !measure_is_cancelled(&st)) {
        if (max_threads < 1) max_threads = 1;
        if (max_threads > 8) max_threads = 8;
        int extra_workers = 0;
        if (max_threads > 1 && st.queue.count > 1) {
            extra_workers = (int)st.queue.count - 1;
            if (extra_workers > max_threads - 1) extra_workers = max_threads - 1;
        }

        if (extra_workers == 0) {
            // Single-threaded fast path: zero thread-spawn overhead.
            hmd_measure_result local = {0, 0, 0, 0, 0};
            hmd_job_vec children = {NULL, 0, 0};
            while (st.queue.count > 0) {
                if (measure_is_cancelled(&st)) { rc = -2; break; }
                hmd_dir_job job = st.queue.items[--st.queue.count];
                children.count = 0;
                int step_rc = measure_open_and_scan(job.path, job.len, job.depth, &st, &local, &children);
                free(job.path);
                if (step_rc == -2) {
                    for (size_t i = 0; i < children.count; i++) free(children.items[i].path);
                    rc = -2;
                    break;
                }
                if (children.count > 0) {
                    if (st.queue.count + children.count > st.queue.capacity) {
                        size_t next = st.queue.capacity ? st.queue.capacity : 64;
                        while (next < st.queue.count + children.count) next *= 2;
                        hmd_dir_job *grown = (hmd_dir_job *)realloc(st.queue.items, next * sizeof(hmd_dir_job));
                        if (grown) {
                            st.queue.items = grown;
                            st.queue.capacity = next;
                        } else {
                            for (size_t i = 0; i < children.count; i++) free(children.items[i].path);
                            local.errors += (int64_t)children.count;
                            children.count = 0;
                        }
                    }
                    if (children.count > 0) {
                        memcpy(st.queue.items + st.queue.count, children.items, children.count * sizeof(hmd_dir_job));
                        st.queue.count += children.count;
                    }
                }
            }
            free(children.items);
            st.total.bytes = add_clamped_i64(st.total.bytes, local.bytes);
            st.total.files += local.files;
            st.total.directories += local.directories;
            st.total.errors += local.errors;
            measure_note_mtime(&st.total, local.newest_mtime);
        } else {
            pthread_t threads[7];
            int spawned = 0;
            for (int i = 0; i < extra_workers; i++) {
                if (pthread_create(&threads[spawned], NULL, measure_worker_main, &st) == 0) {
                    spawned++;
                }
            }
            measure_worker_main(&st);
            for (int i = 0; i < spawned; i++) pthread_join(threads[i], NULL);
            if (__atomic_load_n(&st.aborted, __ATOMIC_RELAXED)) rc = -2;
        }
    }

    job_vec_free_all(&st.queue);
    inode_set_destroy(&st.inodes);
    pthread_mutex_destroy(&st.queue_lock);
    pthread_cond_destroy(&st.queue_cond);

    if (rc == -2 || (cancelled && cancelled(context))) {
        errno = ECANCELED;
        return -2;
    }
    *out = st.total;
    return 0;
}

// --- Bulk directory listing (hmd_list_dir_bulk) ---

typedef struct {
    hmd_bulk_entry *entries;
    size_t count;
    size_t capacity;
    char *names;
    size_t names_len;
    size_t names_cap;
} hmd_bulk_builder;

static int bulk_builder_append(hmd_bulk_builder *b, const char *name, size_t name_len,
                               const hmd_bulk_entry *template_entry) {
    if (name_len > UINT16_MAX) return -1;
    if (b->names_len + name_len + 1 > UINT32_MAX) return -1;
    if (b->count == b->capacity) {
        size_t next = b->capacity ? b->capacity * 2 : 64;
        hmd_bulk_entry *grown = (hmd_bulk_entry *)realloc(b->entries, next * sizeof(hmd_bulk_entry));
        if (!grown) return -1;
        b->entries = grown;
        b->capacity = next;
    }
    if (b->names_len + name_len + 1 > b->names_cap) {
        size_t next = b->names_cap ? b->names_cap * 2 : 2048;
        while (next < b->names_len + name_len + 1) next *= 2;
        char *grown = (char *)realloc(b->names, next);
        if (!grown) return -1;
        b->names = grown;
        b->names_cap = next;
    }
    hmd_bulk_entry entry = *template_entry;
    entry.name_offset = (uint32_t)b->names_len;
    entry.name_length = (uint16_t)name_len;
    memcpy(b->names + b->names_len, name, name_len);
    b->names[b->names_len + name_len] = '\0';
    b->names_len += name_len + 1;
    b->entries[b->count++] = entry;
    return 0;
}

static void fill_entry_from_stat(const struct stat *st, hmd_bulk_entry *e) {
    memset(e, 0, sizeof(*e));
    e->obj_type = mode_to_obj_type(st->st_mode);
    e->device = (uint64_t)st->st_dev;
    e->inode = (uint64_t)st->st_ino;
    e->size = (int64_t)st->st_size;
    e->alloc_bytes = stat_alloc_bytes(st);
    e->links = (uint32_t)st->st_nlink;
#ifdef __APPLE__
    e->mtime_sec = st->st_mtimespec.tv_sec;
    e->mtime_nsec = st->st_mtimespec.tv_nsec;
    e->ctime_sec = st->st_ctimespec.tv_sec;
    e->ctime_nsec = st->st_ctimespec.tv_nsec;
#else
    e->mtime_sec = st->st_mtim.tv_sec;
    e->mtime_nsec = st->st_mtim.tv_nsec;
    e->ctime_sec = st->st_ctim.tv_sec;
    e->ctime_nsec = st->st_ctim.tv_nsec;
#endif
}

static int list_dir_posix(int fd, hmd_bulk_builder *b, int64_t *errors) {
    DIR *dir = fdopendir(fd);
    if (!dir) {
        close(fd);
        return -1;
    }
    struct dirent *entry;
    errno = 0;
    while ((entry = readdir(dir))) {
        const char *name = entry->d_name;
        if (name[0] == '.' && (name[1] == '\0' || (name[1] == '.' && name[2] == '\0'))) continue;
        struct stat st;
        if (fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
            (*errors)++;
            errno = 0;
            continue;
        }
        hmd_bulk_entry item;
        fill_entry_from_stat(&st, &item);
        if (bulk_builder_append(b, name, strlen(name), &item) != 0) {
            (*errors)++;
        }
        errno = 0;
    }
    if (errno != 0) (*errors)++;
    closedir(dir);
    return 0;
}

int hmd_list_dir_bulk(const char *path, hmd_bulk_dir *out) {
    if (!path || !out) { errno = EINVAL; return -1; }
    memset(out, 0, sizeof(*out));
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return -1;
    struct stat root_stat;
    if (fstat(fd, &root_stat) != 0 || !S_ISDIR(root_stat.st_mode)) {
        int saved = errno;
        close(fd);
        errno = saved ? saved : ENOTDIR;
        return -1;
    }
    out->root_device = (uint64_t)root_stat.st_dev;

    hmd_bulk_builder b;
    memset(&b, 0, sizeof(b));
    int64_t errors = 0;

#ifdef __APPLE__
    struct attrlist al;
    memset(&al, 0, sizeof(al));
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_ERROR | ATTR_CMN_NAME |
                    ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME |
                    ATTR_CMN_CHGTIME | ATTR_CMN_FNDRINFO | ATTR_CMN_FILEID;
    al.fileattr = ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH;

    char buf[65536];
    int used_fallback = 0;
    for (;;) {
        int count = getattrlistbulk(fd, &al, buf, sizeof(buf), 0);
        if (count == 0) break;
        if (count < 0) {
            if (errno == EINTR) continue;
            if (errno == ENOTSUP || errno == EINVAL) {
                (void)lseek(fd, 0, SEEK_SET);
                b.count = 0;
                b.names_len = 0;
                errors = 0;
                if (list_dir_posix(fd, &b, &errors) != 0) {
                    free(b.entries);
                    free(b.names);
                    return -1;
                }
                used_fallback = 1;
                break;
            }
            errors++;
            break;
        }
        char *p = buf;
        char *buf_end = buf + sizeof(buf);
        for (int i = 0; i < count; i++) {
            if (p + sizeof(uint32_t) > buf_end) break;
            uint32_t entry_len;
            memcpy(&entry_len, p, sizeof(uint32_t));
            if (entry_len < sizeof(uint32_t) + sizeof(attribute_set_t) || p + entry_len > buf_end) break;
            char *entry_end = p + entry_len;
            char *cur = p + sizeof(uint32_t);
            p = entry_end;

            attribute_set_t ret;
            memcpy(&ret, cur, sizeof(attribute_set_t));
            cur += sizeof(attribute_set_t);

            if (ret.commonattr & ATTR_CMN_ERROR) {
                if (cur + sizeof(uint32_t) > entry_end) continue;
                uint32_t entry_err;
                memcpy(&entry_err, cur, sizeof(uint32_t));
                cur += sizeof(uint32_t);
                if (entry_err != 0) { errors++; continue; }
            }

            const char *name = NULL;
            size_t name_len = 0;
            if (ret.commonattr & ATTR_CMN_NAME) {
                if (cur + sizeof(attrreference_t) > entry_end) continue;
                attrreference_t ref;
                memcpy(&ref, cur, sizeof(attrreference_t));
                char *name_ptr = cur + ref.attr_dataoffset;
                cur += sizeof(attrreference_t);
                if (name_ptr >= entry_end || ref.attr_length == 0 || name_ptr + ref.attr_length > entry_end) continue;
                name = name_ptr;
                name_len = strnlen(name, ref.attr_length);
            }
            if (!name || name_len == 0) continue;
            if (name[0] == '.' && (name_len == 1 || (name_len == 2 && name[1] == '.'))) continue;

            dev_t dev = 0;
            fsobj_type_t objtype = VNON;
            struct timespec mtime = {0, 0}, ctime = {0, 0};
            uint8_t fndr[32];
            memset(fndr, 0, sizeof(fndr));
            uint64_t fileid = 0;
            uint32_t links = 1;
            off_t allocsz = 0, datalen = 0;

            if (ret.commonattr & ATTR_CMN_DEVID) {
                if (cur + sizeof(dev_t) > entry_end) continue;
                memcpy(&dev, cur, sizeof(dev_t));
                cur += sizeof(dev_t);
            }
            if (ret.commonattr & ATTR_CMN_OBJTYPE) {
                if (cur + sizeof(fsobj_type_t) > entry_end) continue;
                memcpy(&objtype, cur, sizeof(fsobj_type_t));
                cur += sizeof(fsobj_type_t);
            }
            if (ret.commonattr & ATTR_CMN_MODTIME) {
                if (cur + sizeof(struct timespec) > entry_end) continue;
                memcpy(&mtime, cur, sizeof(struct timespec));
                cur += sizeof(struct timespec);
            }
            if (ret.commonattr & ATTR_CMN_CHGTIME) {
                if (cur + sizeof(struct timespec) > entry_end) continue;
                memcpy(&ctime, cur, sizeof(struct timespec));
                cur += sizeof(struct timespec);
            }
            if (ret.commonattr & ATTR_CMN_FNDRINFO) {
                if (cur + 32 > entry_end) continue;
                memcpy(fndr, cur, 32);
                cur += 32;
            }
            if (ret.commonattr & ATTR_CMN_FILEID) {
                if (cur + sizeof(uint64_t) > entry_end) continue;
                memcpy(&fileid, cur, sizeof(uint64_t));
                cur += sizeof(uint64_t);
            }
            if (ret.fileattr & ATTR_FILE_LINKCOUNT) {
                if (cur + sizeof(uint32_t) > entry_end) continue;
                memcpy(&links, cur, sizeof(uint32_t));
                cur += sizeof(uint32_t);
            }
            if (ret.fileattr & ATTR_FILE_ALLOCSIZE) {
                if (cur + sizeof(off_t) > entry_end) continue;
                memcpy(&allocsz, cur, sizeof(off_t));
                cur += sizeof(off_t);
            }
            if (ret.fileattr & ATTR_FILE_DATALENGTH) {
                if (cur + sizeof(off_t) > entry_end) continue;
                memcpy(&datalen, cur, sizeof(off_t));
                cur += sizeof(off_t);
            }

            uint8_t has_bundle = (objtype == VDIR && (ret.commonattr & ATTR_CMN_FNDRINFO) && ((fndr[8] & 0x20) != 0)) ? 1 : 0;
            int missing_common = !(ret.commonattr & ATTR_CMN_DEVID) ||
                                 !(ret.commonattr & ATTR_CMN_OBJTYPE) ||
                                 !(ret.commonattr & ATTR_CMN_FILEID) ||
                                 !(ret.commonattr & ATTR_CMN_MODTIME) ||
                                 !(ret.commonattr & ATTR_CMN_CHGTIME);
            int missing_file = (objtype == VREG) &&
                               (!(ret.fileattr & ATTR_FILE_ALLOCSIZE) ||
                                !(ret.fileattr & ATTR_FILE_DATALENGTH));

            hmd_bulk_entry item;
            if (missing_common || missing_file) {
                struct stat st;
                if (fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
                    errors++;
                    continue;
                }
                fill_entry_from_stat(&st, &item);
                item.has_bundle_bit = (item.obj_type == HMD_OBJ_DIR) ? has_bundle : 0;
            } else {
                memset(&item, 0, sizeof(item));
                if (objtype == VREG) item.obj_type = HMD_OBJ_REG;
                else if (objtype == VDIR) item.obj_type = HMD_OBJ_DIR;
                else if (objtype == VLNK) item.obj_type = HMD_OBJ_LNK;
                else item.obj_type = HMD_OBJ_OTHER;
                item.has_bundle_bit = has_bundle;
                item.device = (uint64_t)dev;
                item.inode = fileid;
                item.size = (int64_t)datalen;
                item.alloc_bytes = allocsz > 0 ? (int64_t)allocsz : 0;
                item.mtime_sec = mtime.tv_sec;
                item.mtime_nsec = mtime.tv_nsec;
                item.ctime_sec = ctime.tv_sec;
                item.ctime_nsec = ctime.tv_nsec;
                item.links = links;
            }
            if (bulk_builder_append(&b, name, name_len, &item) != 0) {
                errors++;
            }
        }
    }
    if (!used_fallback) close(fd);
#else
    if (list_dir_posix(fd, &b, &errors) != 0) {
        free(b.entries);
        free(b.names);
        return -1;
    }
#endif

    out->entries = b.entries;
    out->count = b.count;
    out->names = b.names;
    out->names_length = b.names_len;
    out->errors = errors;
    return 0;
}

void hmd_free_bulk_dir(hmd_bulk_dir *dir) {
    if (!dir) return;
    free(dir->entries);
    free(dir->names);
    memset(dir, 0, sizeof(*dir));
}

// --- Fast safe preflight verification (hmd_verify_removable_tree) ---

static inline unsigned char ascii_lower(unsigned char c) {
    return (c >= 'A' && c <= 'Z') ? (unsigned char)(c + ('a' - 'A')) : c;
}

static inline int is_vcs_name(const char *name) {
    if (name[0] != '.') return 0;
    unsigned char c1 = ascii_lower((unsigned char)name[1]);
    if (c1 == '\0') return 0;
    unsigned char c2 = ascii_lower((unsigned char)name[2]);
    if (c2 == '\0') return 0;
    unsigned char c3 = ascii_lower((unsigned char)name[3]);
    if (c3 == '\0') return c1 == 'h' && c2 == 'g';
    if (name[4] != '\0') return 0;
    return (c1 == 'g' && c2 == 'i' && c3 == 't') || (c1 == 's' && c2 == 'v' && c3 == 'n');
}

typedef struct {
    uint64_t expected_device;
    uint64_t expected_mount_id;
    int (*cancelled)(void *);
    void *cancel_ctx;

    pthread_mutex_t q_lock;
    pthread_cond_t q_cond;
    hmd_job_vec queue;
    int active_workers;
    int stop_reason; // HMD_REMOVE_OK while clean, otherwise first failure reason
} hmd_verify_state;

static inline int verify_get_stop(hmd_verify_state *st) {
    int r = __atomic_load_n(&st->stop_reason, __ATOMIC_RELAXED);
    if (r != HMD_REMOVE_OK) return r;
    if (st->cancelled && st->cancelled(st->cancel_ctx)) {
        int expected = HMD_REMOVE_OK;
        __atomic_compare_exchange_n(&st->stop_reason, &expected, HMD_REMOVE_CANCELLED,
                                    0, __ATOMIC_RELAXED, __ATOMIC_RELAXED);
        return HMD_REMOVE_CANCELLED;
    }
    return HMD_REMOVE_OK;
}

static inline void verify_fail(hmd_verify_state *st, int reason) {
    int expected = HMD_REMOVE_OK;
    __atomic_compare_exchange_n(&st->stop_reason, &expected, reason,
                                0, __ATOMIC_RELAXED, __ATOMIC_RELAXED);
}

static void job_vec_truncate(hmd_job_vec *vec, size_t count) {
    while (vec->count > count) free(vec->items[--vec->count].path);
}

// A directory below the root that holds `.git`/`.hg`/`.svn` is a repository. It is kept
// whole: the walk does not enter it, and `hmd_remove_tree` leaves it in place.
// The root itself is refused, because removing around it would empty a repository.
static int verify_dir_posix(hmd_verify_state *st, int fd, const char *dir_path, size_t dir_len,
                            int depth, hmd_job_vec *subdirs) {
    size_t first_subdir = subdirs->count;
    DIR *dir = fdopendir(fd);
    if (!dir) {
        close(fd);
        verify_fail(st, HMD_REMOVE_IO_ERROR);
        return -1;
    }
    int dirfd_val = dirfd(dir);
    struct dirent *de;
    unsigned int tick = 0;
    while ((de = readdir(dir)) != NULL) {
        if ((++tick & 255u) == 0 && verify_get_stop(st) != HMD_REMOVE_OK) break;
        const char *name = de->d_name;
        if (name[0] == '.' && (name[1] == '\0' || (name[1] == '.' && name[2] == '\0'))) continue;
        if (is_vcs_name(name)) {
            if (depth == 0) verify_fail(st, HMD_REMOVE_NESTED_VCS);
            else job_vec_truncate(subdirs, first_subdir);
            break;
        }
        hmd_stat info;
        if (hmd_stat_child(dirfd_val, name, &info) != 0) {
            verify_fail(st, HMD_REMOVE_IO_ERROR);
            break;
        }
        if (info.mount_id != st->expected_mount_id || info.device != st->expected_device) {
            verify_fail(st, HMD_REMOVE_MOUNT_OR_SPECIAL);
            break;
        }
        if (!S_ISREG(info.mode) && !S_ISDIR(info.mode) && !S_ISLNK(info.mode)) {
            verify_fail(st, HMD_REMOVE_MOUNT_OR_SPECIAL);
            break;
        }
        if (S_ISDIR(info.mode)) {
            if (depth + 1 > HMD_MEASURE_MAX_DEPTH) {
                verify_fail(st, HMD_REMOVE_TOO_DEEP);
                break;
            }
            if (job_vec_push(subdirs, dir_path, dir_len, name, strlen(name), depth + 1) != 0) {
                verify_fail(st, HMD_REMOVE_IO_ERROR);
                break;
            }
        }
    }
    closedir(dir);
    return 0;
}

static void verify_one_dir(hmd_verify_state *st, const hmd_dir_job *job, hmd_job_vec *subdirs) {
    if (verify_get_stop(st) != HMD_REMOVE_OK) return;
    if (job->depth > HMD_MEASURE_MAX_DEPTH) {
        verify_fail(st, HMD_REMOVE_TOO_DEEP);
        return;
    }
    int fd = open(job->path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        verify_fail(st, HMD_REMOVE_IO_ERROR);
        return;
    }
    hmd_stat dir_st;
    if (hmd_stat_fd(fd, &dir_st) != 0) {
        close(fd);
        verify_fail(st, HMD_REMOVE_IO_ERROR);
        return;
    }
    if (dir_st.mount_id != st->expected_mount_id || dir_st.device != st->expected_device) {
        close(fd);
        verify_fail(st, HMD_REMOVE_MOUNT_OR_SPECIAL);
        return;
    }

#ifdef __APPLE__
    struct attrlist al;
    memset(&al, 0, sizeof(al));
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_DEVID |
                    ATTR_CMN_OBJTYPE | ATTR_CMN_ERROR;

    char buf[65536];
    int used_fallback = 0;
    int is_repository = 0;
    size_t first_subdir = subdirs->count;
    for (;;) {
        if (verify_get_stop(st) != HMD_REMOVE_OK) break;
        int retcount = getattrlistbulk(fd, &al, buf, sizeof(buf), 0);
        if (retcount < 0) {
            if (errno == EINTR) continue;
            if (errno == ENOTSUP || errno == EINVAL) {
                verify_dir_posix(st, fd, job->path, job->len, job->depth, subdirs);
                used_fallback = 1;
            } else {
                verify_fail(st, HMD_REMOVE_IO_ERROR);
            }
            break;
        }
        if (retcount == 0) break;

        const char *p = buf;
        const char *buf_end = buf + sizeof(buf);
        for (int i = 0; i < retcount; i++) {
            if (p + sizeof(uint32_t) > buf_end) break;
            uint32_t entry_len = 0;
            memcpy(&entry_len, p, sizeof(uint32_t));
            if (entry_len == 0 || p + entry_len > buf_end) break;
            const char *entry_end = p + entry_len;
            const char *cur = p + sizeof(uint32_t);
            p = entry_end;

            if (cur + sizeof(attribute_set_t) > entry_end) continue;
            attribute_set_t ret;
            memcpy(&ret, cur, sizeof(attribute_set_t));
            cur += sizeof(attribute_set_t);

            uint32_t entry_err = 0;
            if (ret.commonattr & ATTR_CMN_ERROR) {
                if (cur + sizeof(uint32_t) > entry_end) continue;
                memcpy(&entry_err, cur, sizeof(uint32_t));
                cur += sizeof(uint32_t);
            }

            const char *name = NULL;
            size_t name_len = 0;
            if (ret.commonattr & ATTR_CMN_NAME) {
                if (cur + sizeof(attrreference_t) > entry_end) continue;
                attrreference_t nref;
                memcpy(&nref, cur, sizeof(attrreference_t));
                const char *nptr = cur + nref.attr_dataoffset;
                cur += sizeof(attrreference_t);
                if (nptr >= buf && nptr < entry_end) {
                    name = nptr;
                    size_t max_n = (size_t)(entry_end - nptr);
                    size_t slen = strnlen(name, max_n);
                    if (slen < max_n) name_len = slen;
                    else name = NULL;
                }
            }
            if (entry_err != 0) {
                verify_fail(st, HMD_REMOVE_IO_ERROR);
                break;
            }
            if (!name || name_len == 0) continue;
            if (name[0] == '.' && (name[1] == '\0' || (name[1] == '.' && name[2] == '\0'))) continue;
            if (is_vcs_name(name)) {
                if (job->depth == 0) {
                    verify_fail(st, HMD_REMOVE_NESTED_VCS);
                } else {
                    job_vec_truncate(subdirs, first_subdir);
                    is_repository = 1;
                }
                break;
            }

            dev_t dev = (dev_t)st->expected_device;
            fsobj_type_t objtype = VNON;
            if (ret.commonattr & ATTR_CMN_DEVID) {
                if (cur + sizeof(dev_t) > entry_end) continue;
                memcpy(&dev, cur, sizeof(dev_t));
                cur += sizeof(dev_t);
            }
            if (ret.commonattr & ATTR_CMN_OBJTYPE) {
                if (cur + sizeof(fsobj_type_t) > entry_end) continue;
                memcpy(&objtype, cur, sizeof(fsobj_type_t));
                cur += sizeof(fsobj_type_t);
            }
            if (!(ret.commonattr & ATTR_CMN_DEVID) || !(ret.commonattr & ATTR_CMN_OBJTYPE)) {
                struct stat fst;
                if (fstatat(fd, name, &fst, AT_SYMLINK_NOFOLLOW) != 0) {
                    verify_fail(st, HMD_REMOVE_IO_ERROR);
                    break;
                }
                dev = fst.st_dev;
                if (S_ISREG(fst.st_mode)) objtype = VREG;
                else if (S_ISDIR(fst.st_mode)) objtype = VDIR;
                else if (S_ISLNK(fst.st_mode)) objtype = VLNK;
                else objtype = VNON;
            }

            if ((uint64_t)dev != st->expected_device) {
                verify_fail(st, HMD_REMOVE_MOUNT_OR_SPECIAL);
                break;
            }
            if (objtype != VREG && objtype != VDIR && objtype != VLNK) {
                verify_fail(st, HMD_REMOVE_MOUNT_OR_SPECIAL);
                break;
            }
            if (objtype == VDIR) {
                if (job->depth + 1 > HMD_MEASURE_MAX_DEPTH) {
                    verify_fail(st, HMD_REMOVE_TOO_DEEP);
                    break;
                }
                if (job_vec_push(subdirs, job->path, job->len, name, name_len, job->depth + 1) != 0) {
                    verify_fail(st, HMD_REMOVE_IO_ERROR);
                    break;
                }
            }
        }
        if (is_repository || verify_get_stop(st) != HMD_REMOVE_OK) break;
    }
    if (!used_fallback) close(fd);
#else
    verify_dir_posix(st, fd, job->path, job->len, job->depth, subdirs);
#endif
}

static void *verify_worker(void *arg) {
    hmd_verify_state *st = (hmd_verify_state *)arg;
    hmd_job_vec local_subdirs = {0};

    for (;;) {
        hmd_dir_job job;
        pthread_mutex_lock(&st->q_lock);
        while (st->queue.count == 0 && st->active_workers > 0 &&
               __atomic_load_n(&st->stop_reason, __ATOMIC_RELAXED) == HMD_REMOVE_OK) {
            pthread_cond_wait(&st->q_cond, &st->q_lock);
        }
        if (__atomic_load_n(&st->stop_reason, __ATOMIC_RELAXED) != HMD_REMOVE_OK ||
            st->queue.count == 0) {
            pthread_mutex_unlock(&st->q_lock);
            break;
        }
        job = st->queue.items[--st->queue.count];
        st->active_workers++;
        pthread_mutex_unlock(&st->q_lock);

        local_subdirs.count = 0;
        verify_one_dir(st, &job, &local_subdirs);
        free(job.path);

        pthread_mutex_lock(&st->q_lock);
        if (__atomic_load_n(&st->stop_reason, __ATOMIC_RELAXED) == HMD_REMOVE_OK &&
            local_subdirs.count > 0) {
            if (st->queue.count + local_subdirs.count > st->queue.capacity) {
                size_t next = st->queue.capacity ? st->queue.capacity * 2 : 128;
                while (next < st->queue.count + local_subdirs.count) next *= 2;
                hmd_dir_job *grown = (hmd_dir_job *)realloc(st->queue.items, next * sizeof(hmd_dir_job));
                if (grown) {
                    st->queue.items = grown;
                    st->queue.capacity = next;
                }
            }
            if (st->queue.count + local_subdirs.count <= st->queue.capacity) {
                memcpy(st->queue.items + st->queue.count, local_subdirs.items,
                       local_subdirs.count * sizeof(hmd_dir_job));
                st->queue.count += local_subdirs.count;
            } else {
                for (size_t i = 0; i < local_subdirs.count; i++) free(local_subdirs.items[i].path);
                verify_fail(st, HMD_REMOVE_IO_ERROR);
            }
        } else {
            for (size_t i = 0; i < local_subdirs.count; i++) free(local_subdirs.items[i].path);
        }
        st->active_workers--;
        pthread_cond_broadcast(&st->q_cond);
        pthread_mutex_unlock(&st->q_lock);
    }

    free(local_subdirs.items);
    return NULL;
}

int hmd_verify_removable_tree(const char *root_path,
                              uint64_t expected_device,
                              uint64_t expected_mount_id,
                              uint64_t expected_inode,
                              int max_threads,
                              int (*cancelled)(void *), void *context,
                              int *out_reason) {
    if (out_reason) *out_reason = HMD_REMOVE_OK;
    if (!root_path) {
        if (out_reason) *out_reason = HMD_REMOVE_IO_ERROR;
        return -1;
    }
    if (cancelled && cancelled(context)) {
        if (out_reason) *out_reason = HMD_REMOVE_CANCELLED;
        return -2;
    }

    int root_fd = open(root_path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (root_fd < 0) {
        if (out_reason) *out_reason = HMD_REMOVE_REPLACED;
        return -1;
    }
    hmd_stat root_st;
    if (hmd_stat_fd(root_fd, &root_st) != 0) {
        close(root_fd);
        if (out_reason) *out_reason = HMD_REMOVE_REPLACED;
        return -1;
    }
    close(root_fd);
    if (root_st.device != expected_device ||
        root_st.mount_id != expected_mount_id ||
        root_st.inode != expected_inode) {
        if (out_reason) *out_reason = HMD_REMOVE_REPLACED;
        return -1;
    }

    if (max_threads < 1) max_threads = 1;
    if (max_threads > 8) max_threads = 8;

    hmd_verify_state st;
    memset(&st, 0, sizeof(st));
    st.expected_device = expected_device;
    st.expected_mount_id = expected_mount_id;
    st.cancelled = cancelled;
    st.cancel_ctx = context;
    st.stop_reason = HMD_REMOVE_OK;
    pthread_mutex_init(&st.q_lock, NULL);
    pthread_cond_init(&st.q_cond, NULL);

    size_t root_len = strlen(root_path);
    hmd_dir_job root_job;
    root_job.path = (char *)malloc(root_len + 1);
    if (!root_job.path) {
        pthread_mutex_destroy(&st.q_lock);
        pthread_cond_destroy(&st.q_cond);
        if (out_reason) *out_reason = HMD_REMOVE_IO_ERROR;
        return -1;
    }
    memcpy(root_job.path, root_path, root_len + 1);
    root_job.len = root_len;
    root_job.depth = 0;

    verify_one_dir(&st, &root_job, &st.queue);
    free(root_job.path);

    if (st.stop_reason == HMD_REMOVE_OK && st.queue.count > 0) {
        int nworkers = max_threads;
        if ((size_t)nworkers > st.queue.count) nworkers = (int)st.queue.count;
        if (nworkers <= 1) {
            verify_worker(&st);
        } else {
            pthread_t threads[8];
            int spawned = 0;
            for (int i = 0; i < nworkers - 1; i++) {
                if (pthread_create(&threads[spawned], NULL, verify_worker, &st) == 0) {
                    spawned++;
                }
            }
            verify_worker(&st);
            for (int i = 0; i < spawned; i++) pthread_join(threads[i], NULL);
        }
    }

    int reason = st.stop_reason;
    job_vec_free_all(&st.queue);
    pthread_mutex_destroy(&st.q_lock);
    pthread_cond_destroy(&st.q_cond);

    if (out_reason) *out_reason = reason;
    if (reason == HMD_REMOVE_CANCELLED) return -2;
    return reason == HMD_REMOVE_OK ? 0 : -1;
}

// --- Parallel safe tree removal (hmd_remove_tree) ---

typedef struct {
    int root_fd;
    uint64_t expected_device;
    uint64_t expected_mount_id;
    int (*cancelled)(void *);
    void *cancel_ctx;

    char **top_subdirs;
    uint64_t *top_inodes;
    int64_t *top_bytes;
    size_t top_count;
    size_t next_idx;
    pthread_mutex_t lock;
    int64_t total_bytes;
    int64_t *live_bytes;
    int kept_repositories;
    int stop_reason;
} hmd_remove_state;

static inline int remove_get_stop(hmd_remove_state *st) {
    int r = __atomic_load_n(&st->stop_reason, __ATOMIC_RELAXED);
    if (r != HMD_REMOVE_OK) return r;
    if (st->cancelled && st->cancelled(st->cancel_ctx)) {
        int expected = HMD_REMOVE_OK;
        __atomic_compare_exchange_n(&st->stop_reason, &expected, HMD_REMOVE_CANCELLED,
                                    0, __ATOMIC_RELAXED, __ATOMIC_RELAXED);
        return HMD_REMOVE_CANCELLED;
    }
    return HMD_REMOVE_OK;
}

static inline void remove_fail(hmd_remove_state *st, int reason) {
    int expected = HMD_REMOVE_OK;
    __atomic_compare_exchange_n(&st->stop_reason, &expected, reason,
                                0, __ATOMIC_RELAXED, __ATOMIC_RELAXED);
}

static inline int64_t hmd_stat_alloc_bytes(const hmd_stat *info) {
    uint64_t cap = (uint64_t)INT64_MAX / 512ULL;
    return (int64_t)(info->blocks > cap ? cap : info->blocks) * 512LL;
}

// A failed unlink or open is a permission problem when the kernel says so
// (an immutable flag, a file owned by another user). Everything else is I/O.
static inline void remove_fail_errno(hmd_remove_state *st) {
    remove_fail(st, (errno == EACCES || errno == EPERM) ? HMD_REMOVE_PERMISSION : HMD_REMOVE_IO_ERROR);
}

// Bytes of one removed entry, also published to the caller's live counter.
static inline int64_t remove_count(hmd_remove_state *st, int64_t bytes) {
    if (st->live_bytes && bytes > 0) __atomic_add_fetch(st->live_bytes, bytes, __ATOMIC_RELAXED);
    return bytes;
}

// Entries of a directory without owner write or search permission cannot be unlinked.
// Tools such as the Go module cache create whole trees like that. The directory was
// opened without following links and its identity was checked, so granting the owner
// access changes only a folder that is about to be deleted.
static inline void remove_make_writable(int dir_fd, const hmd_stat *info) {
    if ((info->mode & S_IRWXU) == S_IRWXU || info->uid != geteuid()) return;
    (void)fchmod(dir_fd, (mode_t)((info->mode & 07777) | S_IRWXU));
}

// Returns 0 when the directory is now empty, 1 when it still holds a kept repository
// (so the caller must leave it in place), and -1 on failure.
static int remove_dir_recursive(hmd_remove_state *st, int dirfd_val, int depth, int64_t *out_bytes) {
    *out_bytes = 0;
    if (remove_get_stop(st) != HMD_REMOVE_OK) return -1;
    if (depth > HMD_MEASURE_MAX_DEPTH) {
        remove_fail(st, HMD_REMOVE_TOO_DEEP);
        return -1;
    }
    int dup_fd = dup(dirfd_val);
    if (dup_fd < 0) {
        remove_fail(st, HMD_REMOVE_IO_ERROR);
        return -1;
    }
    DIR *dir = fdopendir(dup_fd);
    if (!dir) {
        close(dup_fd);
        remove_fail(st, HMD_REMOVE_IO_ERROR);
        return -1;
    }

    int64_t removed = 0;
    int kept = 0;
    struct dirent *de;
    // Read every name before the first unlink, so a repository is kept whole
    // even when `.git` sorts after its other entries.
    while ((de = readdir(dir)) != NULL) {
        if (is_vcs_name(de->d_name)) {
            closedir(dir);
            __atomic_add_fetch(&st->kept_repositories, 1, __ATOMIC_RELAXED);
            return 1;
        }
    }
    rewinddir(dir);
    unsigned int tick = 0;
    while ((de = readdir(dir)) != NULL) {
        if ((++tick & 127u) == 0 && remove_get_stop(st) != HMD_REMOVE_OK) break;
        const char *name = de->d_name;
        if (name[0] == '.' && (name[1] == '\0' || (name[1] == '.' && name[2] == '\0'))) continue;
        if (is_vcs_name(name)) {
            remove_fail(st, HMD_REMOVE_NESTED_VCS);
            break;
        }
        hmd_stat info;
        if (hmd_stat_child(dirfd_val, name, &info) != 0) {
            remove_fail(st, HMD_REMOVE_IO_ERROR);
            break;
        }
        if (info.mount_id != st->expected_mount_id || info.device != st->expected_device) {
            remove_fail(st, HMD_REMOVE_MOUNT_OR_SPECIAL);
            break;
        }
        int is_dir = S_ISDIR(info.mode);
        if (!is_dir && !S_ISREG(info.mode) && !S_ISLNK(info.mode)) {
            remove_fail(st, HMD_REMOVE_MOUNT_OR_SPECIAL);
            break;
        }
        if (is_dir) {
            int child_fd = openat(dirfd_val, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            if (child_fd < 0) {
                remove_fail_errno(st);
                break;
            }
            hmd_stat child_st;
            if (hmd_stat_fd(child_fd, &child_st) != 0 ||
                child_st.device != info.device ||
                child_st.mount_id != info.mount_id ||
                child_st.inode != info.inode) {
                close(child_fd);
                remove_fail(st, HMD_REMOVE_REPLACED);
                break;
            }
            remove_make_writable(child_fd, &child_st);
            int64_t child_bytes = 0;
            int rc = remove_dir_recursive(st, child_fd, depth + 1, &child_bytes);
            close(child_fd);
            if (rc < 0) break;
            removed = add_clamped_i64(removed, child_bytes);
            if (rc > 0) {
                kept = 1;
                continue;
            }
            if (unlinkat(dirfd_val, name, AT_REMOVEDIR) != 0) {
                remove_fail_errno(st);
                break;
            }
            removed = add_clamped_i64(removed, remove_count(st, hmd_stat_alloc_bytes(&info)));
        } else {
            if (unlinkat(dirfd_val, name, 0) != 0) {
                remove_fail_errno(st);
                break;
            }
            removed = add_clamped_i64(removed, remove_count(st, hmd_stat_alloc_bytes(&info)));
        }
    }
    closedir(dir);
    *out_bytes = removed;
    if (remove_get_stop(st) != HMD_REMOVE_OK) return -1;
    return kept;
}

static void *remove_worker(void *arg) {
    hmd_remove_state *st = (hmd_remove_state *)arg;
    int64_t worker_bytes = 0;

    for (;;) {
        if (remove_get_stop(st) != HMD_REMOVE_OK) break;
        pthread_mutex_lock(&st->lock);
        size_t idx = st->next_idx;
        if (idx >= st->top_count) {
            pthread_mutex_unlock(&st->lock);
            break;
        }
        st->next_idx = idx + 1;
        pthread_mutex_unlock(&st->lock);

        const char *name = st->top_subdirs[idx];
        uint64_t expected_ino = st->top_inodes[idx];
        int child_fd = openat(st->root_fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (child_fd < 0) {
            remove_fail_errno(st);
            break;
        }
        hmd_stat child_st;
        if (hmd_stat_fd(child_fd, &child_st) != 0 ||
            child_st.device != st->expected_device ||
            child_st.mount_id != st->expected_mount_id ||
            child_st.inode != expected_ino) {
            close(child_fd);
            remove_fail(st, HMD_REMOVE_REPLACED);
            break;
        }
        remove_make_writable(child_fd, &child_st);
        int64_t sub_bytes = 0;
        int rc = remove_dir_recursive(st, child_fd, 1, &sub_bytes);
        close(child_fd);
        if (rc < 0) break;
        worker_bytes = add_clamped_i64(worker_bytes, sub_bytes);
        if (rc > 0) continue;
        if (unlinkat(st->root_fd, name, AT_REMOVEDIR) != 0) {
            remove_fail_errno(st);
            break;
        }
        worker_bytes = add_clamped_i64(worker_bytes, remove_count(st, st->top_bytes[idx]));
    }

    pthread_mutex_lock(&st->lock);
    st->total_bytes = add_clamped_i64(st->total_bytes, worker_bytes);
    pthread_mutex_unlock(&st->lock);
    return NULL;
}

static int dir_is_empty(int dirfd_val) {
    int dup_fd = dup(dirfd_val);
    if (dup_fd < 0) return 0;
    DIR *dir = fdopendir(dup_fd);
    if (!dir) {
        close(dup_fd);
        return 0;
    }
    int empty = 1;
    struct dirent *de;
    while ((de = readdir(dir)) != NULL) {
        const char *name = de->d_name;
        if (name[0] == '.' && (name[1] == '\0' || (name[1] == '.' && name[2] == '\0'))) continue;
        empty = 0;
        break;
    }
    closedir(dir);
    return empty;
}

int hmd_remove_tree(const char *parent_path,
                    const char *name,
                    uint64_t expected_device,
                    uint64_t expected_mount_id,
                    uint64_t expected_inode,
                    int max_threads,
                    int (*cancelled)(void *), void *context,
                    int64_t *out_bytes,
                    int *out_kept_repositories,
                    int64_t *live_bytes,
                    int *out_reason) {
    if (out_bytes) *out_bytes = 0;
    if (out_kept_repositories) *out_kept_repositories = 0;
    if (out_reason) *out_reason = HMD_REMOVE_OK;
    if (!parent_path || !name || !name[0]) {
        if (out_reason) *out_reason = HMD_REMOVE_IO_ERROR;
        return -1;
    }
    if (cancelled && cancelled(context)) {
        if (out_reason) *out_reason = HMD_REMOVE_CANCELLED;
        return -2;
    }

    int parent_fd = open(parent_path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (parent_fd < 0) {
        if (out_reason) *out_reason = HMD_REMOVE_IO_ERROR;
        return -1;
    }
    int root_fd = openat(parent_fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (root_fd < 0) {
        close(parent_fd);
        if (out_reason) *out_reason = HMD_REMOVE_REPLACED;
        return -1;
    }
    hmd_stat root_st;
    if (hmd_stat_fd(root_fd, &root_st) != 0 ||
        root_st.device != expected_device ||
        root_st.mount_id != expected_mount_id ||
        root_st.inode != expected_inode) {
        close(root_fd);
        close(parent_fd);
        if (out_reason) *out_reason = HMD_REMOVE_REPLACED;
        return -1;
    }

    if (max_threads < 1) max_threads = 1;
    if (max_threads > 8) max_threads = 8;

    hmd_remove_state st;
    memset(&st, 0, sizeof(st));
    st.root_fd = root_fd;
    st.expected_device = expected_device;
    st.expected_mount_id = expected_mount_id;
    st.cancelled = cancelled;
    st.cancel_ctx = context;
    st.live_bytes = live_bytes;
    st.stop_reason = HMD_REMOVE_OK;
    pthread_mutex_init(&st.lock, NULL);
    remove_make_writable(root_fd, &root_st);

    size_t top_cap = 0;
    int dup_fd = dup(root_fd);
    if (dup_fd < 0) {
        remove_fail(&st, HMD_REMOVE_IO_ERROR);
    } else {
        DIR *dir = fdopendir(dup_fd);
        if (!dir) {
            close(dup_fd);
            remove_fail(&st, HMD_REMOVE_IO_ERROR);
        } else {
            struct dirent *de;
            unsigned int tick = 0;
            while ((de = readdir(dir)) != NULL) {
                if ((++tick & 127u) == 0 && remove_get_stop(&st) != HMD_REMOVE_OK) break;
                const char *ename = de->d_name;
                if (ename[0] == '.' && (ename[1] == '\0' || (ename[1] == '.' && ename[2] == '\0'))) continue;
                if (is_vcs_name(ename)) {
                    remove_fail(&st, HMD_REMOVE_NESTED_VCS);
                    break;
                }
                hmd_stat info;
                if (hmd_stat_child(root_fd, ename, &info) != 0) {
                    remove_fail(&st, HMD_REMOVE_IO_ERROR);
                    break;
                }
                if (info.mount_id != expected_mount_id || info.device != expected_device) {
                    remove_fail(&st, HMD_REMOVE_MOUNT_OR_SPECIAL);
                    break;
                }
                if (S_ISDIR(info.mode)) {
                    if (st.top_count == top_cap) {
                        size_t next_cap = top_cap ? top_cap * 2 : 32;
                        char **g_names = (char **)realloc(st.top_subdirs, next_cap * sizeof(char *));
                        uint64_t *g_inos = (uint64_t *)realloc(st.top_inodes, next_cap * sizeof(uint64_t));
                        int64_t *g_bytes = (int64_t *)realloc(st.top_bytes, next_cap * sizeof(int64_t));
                        if (!g_names || !g_inos || !g_bytes) {
                            if (g_names) st.top_subdirs = g_names;
                            if (g_inos) st.top_inodes = g_inos;
                            if (g_bytes) st.top_bytes = g_bytes;
                            remove_fail(&st, HMD_REMOVE_IO_ERROR);
                            break;
                        }
                        st.top_subdirs = g_names;
                        st.top_inodes = g_inos;
                        st.top_bytes = g_bytes;
                        top_cap = next_cap;
                    }
                    char *copy = strdup(ename);
                    if (!copy) {
                        remove_fail(&st, HMD_REMOVE_IO_ERROR);
                        break;
                    }
                    st.top_subdirs[st.top_count] = copy;
                    st.top_inodes[st.top_count] = info.inode;
                    st.top_bytes[st.top_count] = hmd_stat_alloc_bytes(&info);
                    st.top_count++;
                } else if (S_ISREG(info.mode) || S_ISLNK(info.mode)) {
                    if (unlinkat(root_fd, ename, 0) != 0) {
                        remove_fail_errno(&st);
                        break;
                    }
                    st.total_bytes = add_clamped_i64(st.total_bytes, remove_count(&st, hmd_stat_alloc_bytes(&info)));
                } else {
                    remove_fail(&st, HMD_REMOVE_MOUNT_OR_SPECIAL);
                    break;
                }
            }
            closedir(dir);
        }
    }

    if (st.stop_reason == HMD_REMOVE_OK && st.top_count > 0) {
        int nworkers = max_threads;
        if ((size_t)nworkers > st.top_count) nworkers = (int)st.top_count;
        if (nworkers <= 1) {
            remove_worker(&st);
        } else {
            pthread_t threads[8];
            int spawned = 0;
            for (int i = 0; i < nworkers - 1; i++) {
                if (pthread_create(&threads[spawned], NULL, remove_worker, &st) == 0) {
                    spawned++;
                }
            }
            remove_worker(&st);
            for (int i = 0; i < spawned; i++) pthread_join(threads[i], NULL);
        }
    }

    for (size_t i = 0; i < st.top_count; i++) free(st.top_subdirs[i]);
    free(st.top_subdirs);
    free(st.top_inodes);
    free(st.top_bytes);

    if (st.stop_reason == HMD_REMOVE_OK) {
        hmd_stat after_st;
        if (hmd_stat_child(parent_fd, name, &after_st) != 0 ||
            after_st.device != expected_device ||
            after_st.mount_id != expected_mount_id ||
            after_st.inode != expected_inode ||
            (st.kept_repositories == 0 && !dir_is_empty(root_fd))) {
            st.stop_reason = HMD_REMOVE_REPLACED;
        }
    }

    close(root_fd);

    if (st.stop_reason == HMD_REMOVE_OK && st.kept_repositories == 0) {
        if (unlinkat(parent_fd, name, AT_REMOVEDIR) != 0) {
            st.stop_reason = (errno == EACCES || errno == EPERM) ? HMD_REMOVE_PERMISSION : HMD_REMOVE_IO_ERROR;
        } else {
            st.total_bytes = add_clamped_i64(st.total_bytes, remove_count(&st, hmd_stat_alloc_bytes(&root_st)));
        }
    }

    close(parent_fd);
    pthread_mutex_destroy(&st.lock);

    if (out_bytes) *out_bytes = st.total_bytes;
    if (out_kept_repositories) *out_kept_repositories = st.kept_repositories;
    if (out_reason) *out_reason = st.stop_reason;
    if (st.stop_reason == HMD_REMOVE_CANCELLED) return -2;
    return st.stop_reason == HMD_REMOVE_OK ? 0 : -1;
}
