#define _POSIX_C_SOURCE 200809L
#include "agent.h"
#include <errno.h>
#include <stdio.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#include <ws2tcpip.h>
#define socket_error() WSAGetLastError()
#define WOULD_BLOCK(e) ((e) == WSAEWOULDBLOCK || (e) == WSAEINPROGRESS)
#define close_socket closesocket
#else
#include <fcntl.h>
#include <netdb.h>
#include <sys/socket.h>
#include <sys/select.h>
#include <time.h>
#include <unistd.h>
#define socket_error() errno
#define WOULD_BLOCK(e) ((e) == EAGAIN || (e) == EWOULDBLOCK || (e) == EINPROGRESS)
#define close_socket close
#endif

uint64_t agent_now_ms(void)
{
#ifdef _WIN32
    return GetTickCount64();
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000 + (uint64_t)ts.tv_nsec / 1000000;
#endif
}

static int ready(agent_socket fd, int writing, uint64_t deadline)
{
    for (;;) {
        fd_set set;
        struct timeval tv;
        uint64_t now = agent_now_ms(), left;
        int rc;
        if (now >= deadline) return -1;
        left = deadline - now;
        tv.tv_sec = (long)(left / 1000);
        tv.tv_usec = (long)(left % 1000) * 1000;
        FD_ZERO(&set);
        FD_SET(fd, &set);
        rc = select((int)fd + 1, writing ? NULL : &set, writing ? &set : NULL, NULL, &tv);
#ifdef AGENT_TRACE
        fprintf(stderr, "select fd=%llu rc=%d error=%d\n", (unsigned long long)fd, rc, socket_error());
#endif
        if (rc > 0) return 0;
        // A signal interrupts the wait so SIGTERM can stop the foreground agent.
        return -1;
    }
}

void agent_tcp_close(struct agent_tcp *tcp)
{
    if (tcp->fd != AGENT_INVALID) close_socket(tcp->fd);
    tcp->fd = AGENT_INVALID;
    tcp->used = 0;
}

int agent_tcp_connect(struct agent_tcp *tcp, const char *host, const char *port, unsigned timeout_ms)
{
    struct addrinfo hints, *addresses, *a;
    uint64_t deadline = agent_now_ms() + timeout_ms;
    int rc = -1;
    agent_tcp_close(tcp);
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    rc = getaddrinfo(host, port, &hints, &addresses);
#ifdef AGENT_TRACE
    fprintf(stderr, "resolve %s:%s rc=%d\n", host, port, rc);
#endif
    if (rc) return -1;
    rc = -1;
    for (a = addresses; a; a = a->ai_next) {
        int error = 0;
#ifdef _WIN32
        int error_len = sizeof(error);
        u_long nonblocking = 1;
#else
        socklen_t error_len = sizeof(error);
#endif
        agent_socket fd = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
        if (fd == AGENT_INVALID) continue;
#ifdef _WIN32
        if (ioctlsocket(fd, FIONBIO, &nonblocking)) { close_socket(fd); continue; }
#else
        if (fd >= FD_SETSIZE || fcntl(fd, F_SETFL, O_NONBLOCK) < 0 || fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) {
            close_socket(fd); continue;
        }
#endif
        rc = connect(fd, a->ai_addr, (int)a->ai_addrlen);
#ifdef AGENT_TRACE
        fprintf(stderr, "connect rc=%d error=%d now=%llu deadline=%llu\n", rc, socket_error(),
                (unsigned long long)agent_now_ms(), (unsigned long long)deadline);
#endif
        if (rc == 0 || (WOULD_BLOCK(socket_error()) && ready(fd, 1, deadline) == 0 &&
            getsockopt(fd, SOL_SOCKET, SO_ERROR, (char *)&error, &error_len) == 0 && !error)) {
            tcp->fd = fd;
            rc = 0;
            break;
        }
        close_socket(fd);
#ifdef AGENT_TRACE
        fprintf(stderr, "connect rejected socket_error=%d so_error=%d\n", socket_error(), error);
#endif
        rc = -1;
    }
    freeaddrinfo(addresses);
    return rc;
}

static int send_all(agent_socket fd, const char *data, size_t size, uint64_t deadline)
{
    while (size) {
        int count;
        if (ready(fd, 1, deadline)) return -1;
        count = send(fd, data, (int)size, 0);
        if (count < 0 && (WOULD_BLOCK(socket_error()) || socket_error() == EINTR)) continue;
        if (count <= 0) return -1;
        data += count;
        size -= (size_t)count;
    }
    return 0;
}

int agent_tcp_exchange(struct agent_tcp *tcp, const char *body, char *response, unsigned timeout_ms)
{
    size_t length = strlen(body);
    uint64_t deadline = agent_now_ms() + timeout_ms;
    if (!length || length > AGENT_FRAME_MAX || strchr(body, '\n') || strchr(body, '\r')) return -1;
    if (send_all(tcp->fd, body, length, deadline) || send_all(tcp->fd, "\n", 1, deadline)) goto fail;
    for (;;) {
        char *end = memchr(tcp->buffer, '\n', tcp->used);
        int count;
        if (end) {
            size_t size = (size_t)(end - tcp->buffer), consumed = size + 1;
            if (size && tcp->buffer[size - 1] == '\r') size--;
            if (!size || memchr(tcp->buffer, '\0', size)) goto fail;
            memcpy(response, tcp->buffer, size);
            response[size] = '\0';
            tcp->used -= consumed;
            memmove(tcp->buffer, tcp->buffer + consumed, tcp->used);
            return 0;
        }
        if (tcp->used == sizeof(tcp->buffer) || ready(tcp->fd, 0, deadline)) goto fail;
        count = recv(tcp->fd, tcp->buffer + tcp->used, (int)(sizeof(tcp->buffer) - tcp->used), 0);
        if (count < 0 && (WOULD_BLOCK(socket_error()) || socket_error() == EINTR)) continue;
        if (count <= 0) goto fail;
        tcp->used += (size_t)count;
    }
fail:
    agent_tcp_close(tcp);
    return -1;
}
