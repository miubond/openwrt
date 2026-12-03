#define _POSIX_C_SOURCE 200809L
#include "agent.h"
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static volatile sig_atomic_t interrupted;

static void stop(int signal_number)
{
    (void)signal_number;
    interrupted = 1;
}

int main(int argc, char **argv)
{
    char imei[AGENT_IMEI_LENGTH + 1];
    int fd, result;
    if (argc != 2 || strncmp(argv[1], "/dev/pts/", 9) || signal(SIGTERM, stop) == SIG_ERR) return 2;
    fd = open(argv[1], O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return 2;
    result = agent_query_imei(fd, imei, &interrupted);
    close(fd);
    return result || puts(imei) < 0 ? 1 : 0;
}
