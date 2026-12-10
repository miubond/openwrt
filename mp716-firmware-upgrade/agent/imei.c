#define _DEFAULT_SOURCE
#define _POSIX_C_SOURCE 200809L
#include "agent.h"
#ifdef __linux__
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <string.h>
#include <strings.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <termios.h>
#include <unistd.h>

enum { AT_TIMEOUT_MS = 1500, AT_MAX_BYTES = 4096, AT_MAX_LINE = 128 };
enum at_result { AT_FAILED, AT_MORE, AT_UNSUPPORTED, AT_OK };

static unsigned modem_major(const char *port)
{
    const char *number;
    unsigned device_major;
    if (!strncmp(port, "/dev/ttyUSB", 11)) {
        number = port + 11;
        device_major = 188;
    } else if (!strncmp(port, "/dev/ttyACM", 11)) {
        number = port + 11;
        device_major = 166;
    } else {
        return 0;
    }
    return *number && number[strspn(number, "0123456789")] == '\0' ? device_major : 0;
}

static int wait_serial(int fd, short event, uint64_t deadline, const volatile sig_atomic_t *stop)
{
    while (!*stop) {
        struct pollfd serial = { fd, event, 0 };
        uint64_t now = agent_now_ms();
        int result;
        if (now >= deadline) break;
        result = poll(&serial, 1, (int)(deadline - now));
        if (result < 0 && errno == EINTR) continue;
        if (*stop || result <= 0 || (serial.revents & (POLLERR | POLLHUP | POLLNVAL))) break;
        return (serial.revents & event) ? 0 : -1;
    }
    return -1;
}

static int write_command(int fd, const char *command, uint64_t deadline, const volatile sig_atomic_t *stop)
{
    size_t remaining = strlen(command);
    while (remaining) {
        ssize_t written;
        if (wait_serial(fd, POLLOUT, deadline, stop)) return -1;
        written = write(fd, command, remaining);
        if (written < 0 && (errno == EAGAIN || errno == EINTR)) continue;
        if (written <= 0) return -1;
        command += written;
        remaining -= (size_t)written;
    }
    return 0;
}

static char *trim_line(char *line)
{
    char *end;
    line += strspn(line, " \t");
    end = line + strlen(line);
    while (end > line && (end[-1] == ' ' || end[-1] == '\t')) *--end = '\0';
    return line;
}

static enum at_result parse_line(char *line, char imei[AGENT_IMEI_LENGTH + 1])
{
    int prefixed;
    size_t size;
    line = trim_line(line);
    if (!strcmp(line, "OK")) return imei[0] ? AT_OK : AT_FAILED;
    if (!strcmp(line, "ERROR")) return AT_UNSUPPORTED;
    if (!strncmp(line, "+CME ERROR:", 11)) {
        char *reason = trim_line(line + 11);
        return !strcmp(reason, "4") || !strcasecmp(reason, "operation not supported") ? AT_UNSUPPORTED : AT_FAILED;
    }
    prefixed = !strncmp(line, "+CGSN:", 6);
    if (prefixed) line = trim_line(line + 6);
    size = strlen(line);
    if (prefixed && size >= 2 && line[0] == '"' && line[size - 1] == '"') {
        line[size - 1] = '\0';
        line++;
        size -= 2;
    }
    if (size != AGENT_IMEI_LENGTH || strspn(line, "0123456789") != AGENT_IMEI_LENGTH)
        return prefixed ? AT_FAILED : AT_MORE;
    if (imei[0] && strcmp(imei, line)) return AT_FAILED;
    memcpy(imei, line, AGENT_IMEI_LENGTH + 1);
    return AT_MORE;
}

static enum at_result query_command(int fd, const char *command, char imei[AGENT_IMEI_LENGTH + 1],
                                    const volatile sig_atomic_t *stop)
{
    uint64_t deadline = agent_now_ms() + AT_TIMEOUT_MS;
    char line[AT_MAX_LINE];
    size_t used = 0, total = 0;
    imei[0] = '\0';
    if (*stop || tcflush(fd, TCIFLUSH) || write_command(fd, command, deadline, stop)) return AT_FAILED;
    while (!wait_serial(fd, POLLIN, deadline, stop)) {
        unsigned char buffer[AT_MAX_LINE];
        ssize_t received = read(fd, buffer, sizeof(buffer));
        if (received < 0 && (errno == EAGAIN || errno == EINTR)) continue;
        if (received <= 0 || (size_t)received > AT_MAX_BYTES - total) break;
        total += (size_t)received;
        for (ssize_t i = 0; i < received; i++) {
            unsigned char byte = buffer[i];
            if (byte == '\r' || byte == '\n') {
                enum at_result result;
                line[used] = '\0';
                result = parse_line(line, imei);
                if (result != AT_MORE) return result;
                used = 0;
            } else {
                if ((byte != '\t' && (byte < 32 || byte > 126)) || used == sizeof(line) - 1) return AT_FAILED;
                line[used++] = (char)byte;
            }
        }
    }
    return AT_FAILED;
}

int agent_query_imei(int fd, char imei[AGENT_IMEI_LENGTH + 1], const volatile sig_atomic_t *stop)
{
    struct termios original, raw;
    enum at_result result = AT_FAILED;
    int restored, flags = fcntl(fd, F_GETFL);
    if (*stop || flags < 0 || !(flags & O_NONBLOCK) || tcgetattr(fd, &original)) return -1;
    raw = original;
    cfmakeraw(&raw);
    raw.c_iflag &= ~(IXOFF | IXANY);
    raw.c_cflag &= ~(CSTOPB | CRTSCTS);
    raw.c_cflag |= CLOCAL | CREAD;
    raw.c_cc[VMIN] = raw.c_cc[VTIME] = 0;
    if (cfsetispeed(&raw, B115200) || cfsetospeed(&raw, B115200)) return -1;
    if (!tcsetattr(fd, TCSANOW, &raw)) {
        result = query_command(fd, "AT+CGSN=1\r", imei, stop);
        if (result == AT_UNSUPPORTED) result = query_command(fd, "AT+CGSN\r", imei, stop);
    }
    do { restored = tcsetattr(fd, TCSANOW, &original); } while (restored < 0 && errno == EINTR);
    return result == AT_OK && restored == 0 && !*stop ? 0 : -1;
}

int agent_read_imei(const char *port, char imei[AGENT_IMEI_LENGTH + 1], const volatile sig_atomic_t *stop)
{
    struct stat before, opened;
    unsigned device_major = modem_major(port);
    int fd, result = -1;
    if (!device_major || lstat(port, &before) || !S_ISCHR(before.st_mode) || major(before.st_rdev) != device_major)
        return -1;
    fd = open(port, O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return -1;
    if (!fstat(fd, &opened) && S_ISCHR(opened.st_mode) && before.st_dev == opened.st_dev &&
        before.st_ino == opened.st_ino && before.st_rdev == opened.st_rdev && !flock(fd, LOCK_EX | LOCK_NB))
        result = agent_query_imei(fd, imei, stop);
    close(fd);
    return result;
}
#endif
