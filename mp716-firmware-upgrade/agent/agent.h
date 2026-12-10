#ifndef MP716_AGENT_H
#define MP716_AGENT_H
#include <stddef.h>
#include <stdint.h>
#ifdef _WIN32
#include <winsock2.h>
typedef SOCKET agent_socket;
#define AGENT_INVALID INVALID_SOCKET
#else
typedef int agent_socket;
#define AGENT_INVALID (-1)
#endif
#define AGENT_FRAME_MAX 65536
#define AGENT_VERSION "1.0.0"
struct agent_tcp {
    agent_socket fd;
    char buffer[AGENT_FRAME_MAX + 1];
    size_t used;
};
uint64_t agent_now_ms(void);
void agent_tcp_close(struct agent_tcp *tcp);
int agent_tcp_connect(struct agent_tcp *tcp, const char *host, const char *port, unsigned timeout_ms);
int agent_tcp_exchange(struct agent_tcp *tcp, const char *body, char *response, unsigned timeout_ms);
int agent_store(const char *source, const char *destination);
#ifdef __linux__
#include <signal.h>
#define AGENT_IMEI_LENGTH 15
int agent_read_imei(const char *port, char imei[AGENT_IMEI_LENGTH + 1], const volatile sig_atomic_t *stop);
/* Query an already-open, nonblocking serial descriptor. */
int agent_query_imei(int fd, char imei[AGENT_IMEI_LENGTH + 1], const volatile sig_atomic_t *stop);
#endif
#endif
