#import "CGVirtualDisplayPrivate.h"

#include <sys/mman.h>
#include <fcntl.h>
#include <unistd.h>

void *tapp_shm_create(const char *name, size_t size) {
    int fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0600);
    if (fd < 0) return NULL;
    if (ftruncate(fd, (off_t)size) != 0) { close(fd); shm_unlink(name); return NULL; }
    void *p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (p == MAP_FAILED) { shm_unlink(name); return NULL; }
    return p;
}

void tapp_shm_unmap(void *addr, size_t size) { munmap(addr, size); }
