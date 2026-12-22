/*
 * SysV shared-memory shim for kernels built without CONFIG_SYSVIPC (this
 * phone's stock kernel has it disabled). Backs shmget/shmat/shmdt/shmctl with
 * a file-backed mmap so PostgreSQL 18 (postgres:18-alpine) can run inside the
 * chroot. ./manage.sh bootstrap compiles this into
 * /usr/local/lib/libsysv_shm_shim.so inside ss-db and LD_PRELOADs it around
 * the postgres binary only (initdb and pg_ctl-spawned postgres inherit it via
 * the wrapper script).
 *
 * Identity: a keyed shmget resolves to the same slot as long as the key is
 * already known in this process, and fork inherits the table, so postgres and
 * its children agree. Two unrelated processes that independently open the
 * same key may still get different shmid values; PostgreSQL itself uses
 * IPC_PRIVATE for its main segment (dynamic_shared_memory_type is mmap), so
 * that limitation does not affect this stack.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
#include <sys/ipc.h>
#include <sys/mman.h>
#include <sys/shm.h>
#include <sys/stat.h>
#include <unistd.h>

#define MAX_SEGS 64
#define MAX_MAPS 16
#define BASE_ID 1000

/* One attached mapping. The lock fd is a separate open file description per
 * attach: flock() is shared, so shmctl can detect "anyone attached" with a
 * non-blocking exclusive try. shmdt closes it without LOCK_UN, so a forked
 * child cannot release the parent's attachment. */
struct mapping {
    void *addr;
    size_t size;
    int lock_fd;
};

static struct {
    int used;
    int removed;
    key_t key;
    int fd;
    size_t size;
    char path[128];
    struct mapping maps[MAX_MAPS];
} segs[MAX_SEGS];

static int has_mappings(int slot) {
    for (int i = 0; i < MAX_MAPS; i++)
        if (segs[slot].maps[i].addr) return 1;
    return 0;
}

static void drop_if_removed(int slot) {
    if (segs[slot].removed && !has_mappings(slot))
        memset(&segs[slot], 0, sizeof(segs[slot]));
}

int shmget(key_t key, size_t size, int shmflg) {
    int slot = -1;

    if (key != IPC_PRIVATE) {
        for (int i = 0; i < MAX_SEGS; i++) {
            if (segs[i].used && !segs[i].removed && segs[i].key == key) {
                if ((shmflg & IPC_CREAT) && (shmflg & IPC_EXCL)) {
                    errno = EEXIST;
                    return -1;
                }
                return BASE_ID + i;
            }
        }
    }
    for (int i = 0; i < MAX_SEGS; i++) {
        if (!segs[i].used) { slot = i; break; }
    }
    if (slot < 0) { errno = ENOSPC; return -1; }

    char path[128];
    if (key == IPC_PRIVATE) {
        snprintf(path, sizeof(path), "/tmp/.sysv_shm_priv_%d_%d", getpid(), slot);
    } else {
        snprintf(path, sizeof(path), "/tmp/.sysv_shm_%d", (int)key);
    }

    int flags = O_RDWR;
    if (shmflg & IPC_CREAT) flags |= O_CREAT;
    if ((shmflg & IPC_CREAT) && (shmflg & IPC_EXCL)) flags |= O_EXCL;

    int fd = open(path, flags, 0600);
    if (fd < 0) return -1;

    if (key == IPC_PRIVATE) unlink(path);

    struct stat st;
    if (fstat(fd, &st) < 0) { close(fd); return -1; }
    /* Only size an empty file: truncating an existing segment would shrink
     * memory another process already mapped. */
    if (st.st_size == 0 && size > 0 && (shmflg & IPC_CREAT)) {
        if (ftruncate(fd, (off_t)size) < 0) { close(fd); return -1; }
        st.st_size = (off_t)size;
    }

    memset(&segs[slot], 0, sizeof(segs[slot]));
    segs[slot].used = 1;
    segs[slot].key = key;
    segs[slot].fd = fd;
    segs[slot].size = size > 0 ? size : (size_t)st.st_size;
    snprintf(segs[slot].path, sizeof(segs[slot].path), "%s", path);
    return BASE_ID + slot;
}

void *shmat(int shmid, const void *shmaddr, int shmflg) {
    int slot = shmid - BASE_ID;
    if (slot < 0 || slot >= MAX_SEGS || !segs[slot].used) {
        errno = EINVAL;
        return (void *)-1;
    }
    int m = -1;
    for (int i = 0; i < MAX_MAPS; i++) {
        if (!segs[slot].maps[i].addr) { m = i; break; }
    }
    if (m < 0) { errno = ENOMEM; return (void *)-1; }

    int prot = PROT_READ | ((shmflg & SHM_RDONLY) ? 0 : PROT_WRITE);
    void *p = mmap((void *)shmaddr, segs[slot].size, prot, MAP_SHARED, segs[slot].fd, 0);
    if (p == MAP_FAILED) return (void *)-1;

    char lock_path[160];
    snprintf(lock_path, sizeof(lock_path), "%s.lock", segs[slot].path);
    int lock_fd = open(lock_path, O_RDWR | O_CREAT, 0600);
    if (lock_fd >= 0) flock(lock_fd, LOCK_SH);

    segs[slot].maps[m].addr = p;
    segs[slot].maps[m].size = segs[slot].size;
    segs[slot].maps[m].lock_fd = lock_fd;
    return p;
}

int shmdt(const void *shmaddr) {
    for (int i = 0; i < MAX_SEGS; i++) {
        if (!segs[i].used) continue;
        for (int j = 0; j < MAX_MAPS; j++) {
            if (segs[i].maps[j].addr == shmaddr) {
                munmap((void *)shmaddr, segs[i].maps[j].size);
                if (segs[i].maps[j].lock_fd >= 0) close(segs[i].maps[j].lock_fd);
                segs[i].maps[j].addr = NULL;
                segs[i].maps[j].size = 0;
                segs[i].maps[j].lock_fd = -1;
                drop_if_removed(i);
                return 0;
            }
        }
    }
    errno = EINVAL;
    return -1;
}

int shmctl(int shmid, int cmd, struct shmid_ds *buf) {
    int slot = shmid - BASE_ID;
    if (slot < 0 || slot >= MAX_SEGS || !segs[slot].used) {
        errno = EINVAL;
        return -1;
    }
    if (cmd == IPC_STAT && buf) {
        memset(buf, 0, sizeof(*buf));
        buf->shm_segsz = segs[slot].size;
        buf->shm_perm.mode = 0600;
        if (!has_mappings(slot)) {
            buf->shm_nattch = 0;
        } else {
            char lock_path[160];
            snprintf(lock_path, sizeof(lock_path), "%s.lock", segs[slot].path);
            int fd = open(lock_path, O_RDWR);
            if (fd >= 0) {
                buf->shm_nattch = flock(fd, LOCK_EX | LOCK_NB) == 0 ? 0 : 1;
                flock(fd, LOCK_UN);
                close(fd);
            } else {
                buf->shm_nattch = 1;
            }
        }
    } else if (cmd == IPC_RMID) {
        if (segs[slot].path[0]) {
            unlink(segs[slot].path);
            char lock_path[160];
            snprintf(lock_path, sizeof(lock_path), "%s.lock", segs[slot].path);
            unlink(lock_path);
        }
        if (segs[slot].fd >= 0) close(segs[slot].fd);
        segs[slot].fd = -1;
        segs[slot].removed = 1;
        drop_if_removed(slot);
    } else if (cmd == IPC_SET) {
        /* Permissions are not enforceable here; accept like the kernel. */
    } else {
        errno = EINVAL;
        return -1;
    }
    return 0;
}
