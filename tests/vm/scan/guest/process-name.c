#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <unistd.h>

int main(int argc, char **argv)
{
    pid_t parent = getppid();
    if (argc < 3 || parent == 1 || prctl(PR_SET_PDEATHSIG, SIGTERM) || getppid() != parent)
        return 1;
    if (prctl(PR_SET_NAME, "comm)\377\n\033Q-name!"))
        return 1;

    char name[64], pending[sizeof name + sizeof ".pending"];
    if (strlen(argv[1]) >= sizeof name)
        return 1;
    strcpy(name, argv[1]);
    snprintf(pending, sizeof pending, "%s.pending", name);
    int ready = open(pending, O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (ready < 0)
        return 1;
    if (strcmp(argv[2], "aggregate") == 0) {
        for (int i = 0; i + 1 < argc; ++i)
            argv[i][strlen(argv[i])] = '_';
    } else if (strcmp(argv[2], "comm") == 0) {
        argv[0][0] = 0;
    }

    const size_t bytes = 32 * 1024 * 1024;
    volatile unsigned char *memory = mmap(NULL, bytes, PROT_READ | PROT_WRITE,
        MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (memory == MAP_FAILED)
        return 1;
    long page = sysconf(_SC_PAGESIZE);
    for (size_t i = 0; i < bytes; i += page)
        memory[i] = 1;
    if (dprintf(ready, "%ld\n", (long)getpid()) < 0 || close(ready) || rename(pending, name))
        return 1;
    for (;;)
        pause();
}
