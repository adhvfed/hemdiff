#ifndef HEMDIFF_POSIX_H
#define HEMDIFF_POSIX_H
#include <stdint.h>
#include <stddef.h>
typedef struct { uint64_t device, mount_id, inode, size, blocks; int64_t mtime_sec, mtime_nsec, ctime_sec, ctime_nsec; uint32_t mode, uid, links; } hmd_stat;
int hmd_open_directory(const char *path);
int hmd_open_child(int parent, const char *name);
int hmd_open_regular(int parent, const char *name);
int hmd_stat_fd(int fd, hmd_stat *out);
int hmd_stat_child(int parent, const char *name, hmd_stat *out);
char *hmd_names(int fd, size_t *length);
int hmd_unlink(int parent, const char *name, int directory);
int hmd_close(int fd);
void hmd_free(void *pointer);
int hmd_private_directory(const char *path);
int hmd_lock(int directory);
int hmd_write(int directory, const char *name, const void *data, size_t length);
char *hmd_read(int directory, const char *name, size_t *length, size_t limit);
int hmd_exists(int directory, const char *name);
int hmd_run(const char *const *argv, char **output, size_t *length, int timeout_seconds, size_t limit, int (*cancelled)(void *), void *context);
char *hmd_read_evidence(int directory, const char *name, size_t *length, size_t limit);
int hmd_machine_id(char *output, size_t capacity);
typedef struct {
    int64_t bytes;
    int64_t files;
    int64_t directories;
    int64_t errors;
    /* Newest modification time of any file or folder inside the tree, in seconds. 0 when empty. */
    int64_t newest_mtime;
} hmd_measure_result;

typedef enum {
    HMD_OBJ_OTHER = 0,
    HMD_OBJ_REG = 1,
    HMD_OBJ_DIR = 2,
    HMD_OBJ_LNK = 3
} hmd_obj_type;

typedef struct {
    uint32_t name_offset;
    uint16_t name_length;
    uint8_t obj_type;
    uint8_t has_bundle_bit;
    uint64_t device;
    uint64_t inode;
    int64_t size;
    int64_t alloc_bytes;
    int64_t mtime_sec;
    int64_t mtime_nsec;
    int64_t ctime_sec;
    int64_t ctime_nsec;
    uint32_t links;
} hmd_bulk_entry;

typedef struct {
    uint64_t root_device;
    hmd_bulk_entry *entries;
    size_t count;
    char *names;
    size_t names_length;
    int64_t errors;
} hmd_bulk_dir;

typedef enum {
    HMD_REMOVE_OK = 0,
    HMD_REMOVE_REPLACED = 1,
    HMD_REMOVE_NESTED_VCS = 2,
    HMD_REMOVE_MOUNT_OR_SPECIAL = 3,
    HMD_REMOVE_TOO_DEEP = 4,
    HMD_REMOVE_IO_ERROR = 5,
    HMD_REMOVE_CANCELLED = 6,
    HMD_REMOVE_PERMISSION = 7
} hmd_remove_reason;

int hmd_has_symlink_in_path(const char *path);
int hmd_measure_tree(const char *root_path, int max_threads,
                     int (*cancelled)(void *), void *context,
                     hmd_measure_result *out);
int hmd_list_dir_bulk(const char *path, hmd_bulk_dir *out);
void hmd_free_bulk_dir(hmd_bulk_dir *dir);
int hmd_verify_removable_tree(const char *root_path,
                              uint64_t expected_device,
                              uint64_t expected_mount_id,
                              uint64_t expected_inode,
                              int max_threads,
                              int (*cancelled)(void *), void *context,
                              int *out_reason);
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
                    int *out_reason);
int64_t hmd_load_i64(const int64_t *value);
uint32_t hmd_uid(void);
int hmd_pid(void);
#endif
