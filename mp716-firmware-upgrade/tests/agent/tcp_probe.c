#include "agent.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
int main(int argc, char **argv)
{
    struct agent_tcp tcp = { AGENT_INVALID, {0}, 0 };
    char response[AGENT_FRAME_MAX + 1];
    unsigned timeout;
    int count, i, rc = 0;
    if (argc != 5) return 2;
    count = atoi(argv[3]); timeout = (unsigned)atoi(argv[4]);
#ifdef _WIN32
    { WSADATA data; if (WSAStartup(MAKEWORD(2, 2), &data)) return 2; }
#else
    signal(SIGPIPE, SIG_IGN);
#endif
    if (agent_tcp_connect(&tcp, "127.0.0.1", argv[2], timeout)) {
#ifdef _WIN32
        fprintf(stderr, "connect: port=%s error=%d\n", argv[2], WSAGetLastError());
#endif
        return 1;
    }
    for (i = 0; i < count; i++) {
        if (agent_tcp_exchange(&tcp, argv[1], response, timeout)) { rc = 1; break; }
        puts(response);
    }
    agent_tcp_close(&tcp);
#ifdef _WIN32
    WSACleanup();
#endif
    return rc;
}
