#define _POSIX_C_SOURCE 200809L
#include "agent.h"
#include <stdio.h>
#include <string.h>
#include <fcntl.h>
#ifdef _WIN32
#include <io.h>
#include <windows.h>
#define sync_file _commit
#define file_number _fileno
#else
#include <unistd.h>
#include <sys/stat.h>
#define sync_file fsync
#define file_number fileno
#endif

/* Source and destination must be on the same filesystem. Caller creates source
 * in a private directory. fsync before rename, then fsync the containing dir. */
int agent_store(const char *source, const char *destination)
{
    FILE *file = fopen(source, "r+b");
    int rc;
    if (!file) return -1;
#ifndef _WIN32
    if (fchmod(file_number(file), 0600)) { fclose(file); return -1; }
#endif
    rc = sync_file(file_number(file));
    if (fclose(file) || rc) return -1;
#ifdef _WIN32
    return MoveFileExA(source, destination, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) ? 0 : -1;
#else
    {
        char parent[1024], *slash;
        int fd;
        if (strlen(destination) >= sizeof(parent)) return -1;
        strcpy(parent, destination);
        slash = strrchr(parent, '/');
        if (!slash) strcpy(parent, ".");
        else if (slash == parent) slash[1] = '\0';
        else *slash = '\0';
        if (rename(source, destination)) return -1;
        fd = open(parent, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        if (fd < 0) return -1;
        rc = fsync(fd);
        close(fd);
        return rc;
    }
#endif
}
