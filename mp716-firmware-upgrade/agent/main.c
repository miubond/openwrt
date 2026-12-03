#define _POSIX_C_SOURCE 200809L
#include "agent.h"
#include "wgenc.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
#include <errno.h>
#include <ctype.h>
#include <fcntl.h>
#include <sys/stat.h>
#ifdef _WIN32
#include <windows.h>
#include <io.h>
#include <process.h>
#include <direct.h>
#define dup _dup
#define dup2 _dup2
#define close _close
#define fileno _fileno
#define unlink _unlink
#else
#include <unistd.h>
#include <sys/wait.h>
#include <sys/file.h>
#include <sys/select.h>
#endif

static volatile sig_atomic_t stopping;
static const char *interpreter = "/usr/bin/ucode";
static const char *backend = "/usr/share/mp716/cloud-report.uc";
static char runtime[768] = "/tmp/mp716-cloud";

#ifdef __linux__
static int runtime_fd = -1;
static const char report_trigger[] = "report.trigger";

static int open_runtime_directory(int normalize_permissions)
{
    struct stat info;
    char path[sizeof(runtime)], *component, *state;
    int fd = open(runtime[0] == '/' ? "/" : ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) return -1;
    strcpy(path, runtime);
    component = strtok_r(path, "/", &state);
    if (!component) goto failed;
    while (component) {
        char *next = strtok_r(NULL, "/", &state);
        int child;
        if (!next && mkdirat(fd, component, 0700) && errno != EEXIST) goto failed;
        child = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (child < 0) goto failed;
        close(fd);
        fd = child;
        component = next;
    }
    if (fstat(fd, &info) || info.st_uid != geteuid()) goto failed;
    if ((info.st_mode & 07777) != 0700 && (!normalize_permissions || fchmod(fd, 0700))) goto failed;
    return fd;
failed:
    close(fd);
    return -1;
}

static int trigger_pending(int fd)
{
    struct stat info;
    if (fstatat(fd, report_trigger, &info, AT_SYMLINK_NOFOLLOW)) return errno == ENOENT ? 0 : -1;
    return S_ISREG(info.st_mode) && info.st_uid == geteuid() && (info.st_mode & 07777) == 0600 &&
           info.st_nlink == 1 && info.st_size == 0 ? 1 : -1;
}

static int queue_report_trigger(int fd)
{
    for (int attempt = 0; attempt < 2; attempt++) {
        int state;
        int marker = openat(fd, report_trigger, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (marker >= 0) return close(marker);
        if (errno != EEXIST) return -1;
        state = trigger_pending(fd);
        if (state) return state == 1 ? 0 : -1;
        // The daemon may have consumed the marker between openat and fstatat.
    }
    return -1;
}

static int take_report_trigger(void)
{
    return trigger_pending(runtime_fd) == 1 && !unlinkat(runtime_fd, report_trigger, 0);
}
#endif

enum transport { TRANSPORT_INVALID, TRANSPORT_TCP, TRANSPORT_BACKEND };

static void stop(int sig) { (void)sig; stopping = 1; }
static void pause_ms(unsigned ms)
{
#ifdef _WIN32
    Sleep(ms);
#else
    struct timeval tv = { (long)(ms / 1000), (long)(ms % 1000) * 1000 };
    select(0, NULL, NULL, NULL, &tv);
#endif
}

/* No server-controlled values become a shell command or an executable name. */
static int run(const char *mode, const char *argument, char *output, size_t capacity)
{
    char path[1024];
    FILE *file;
    int rc;
    snprintf(path, sizeof(path), "%s/control", runtime);
    file = fopen(path, "w+b");
    if (!file) return -1;
#ifdef _WIN32
    {
        int saved = dup(1);
        intptr_t status;
        if (saved < 0 || dup2(fileno(file), 1) < 0) { fclose(file); return -1; }
        status = _spawnl(_P_WAIT, interpreter, interpreter, backend, mode, argument, NULL);
        dup2(saved, 1);
        close(saved);
        rc = status == 0 ? 0 : -1;
    }
#else
    {
        pid_t child = fork();
        int status = 0;
        uint64_t deadline = agent_now_ms() + 90000;
        if (child < 0) { fclose(file); return -1; }
        if (!child) {
            setpgid(0, 0);
            if (dup2(fileno(file), STDOUT_FILENO) < 0) _exit(126);
            execl(interpreter, interpreter, backend, mode, argument, (char *)NULL);
            _exit(127);
        }
        setpgid(child, child);
        for (;;) {
            pid_t result = waitpid(child, &status, WNOHANG);
            if (result == child) break;
            if (result < 0 && errno != EINTR) { fclose(file); return -1; }
            if (stopping || agent_now_ms() >= deadline) {
                kill(-child, SIGKILL);
                while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
                fclose(file);
                return -1;
            }
            pause_ms(50);
        }
        rc = WIFEXITED(status) && WEXITSTATUS(status) == 0 ? 0 : -1;
    }
#endif
    if (output && capacity) {
        size_t size;
        rewind(file);
        size = fread(output, 1, capacity - 1, file);
        output[size] = '\0';
        if (!feof(file) || ferror(file) || memchr(output, '\0', size)) rc = -1;
    }
    fclose(file);
    return rc;
}

static void wait_seconds(unsigned seconds)
{
    uint64_t deadline = agent_now_ms() + (uint64_t)seconds * 1000;
    uint64_t health = agent_now_ms() + 30000;
    while (!stopping && agent_now_ms() < deadline) {
#ifdef __linux__
        if (take_report_trigger()) return;
#endif
        if (agent_now_ms() >= health) {
            if (run("health", NULL, NULL, 0)) fprintf(stderr, "agent: health task failed\n");
            health = agent_now_ms() + 30000;
        }
        pause_ms(100);
    }
}

static enum transport endpoint(char *host, size_t size, char *port, size_t port_size)
{
    char output[2048], *line;
    unsigned long value;
    char *end;
    host[0] = port[0] = '\0';
    if (run("endpoint", NULL, output, sizeof(output))) return TRANSPORT_INVALID;
    if (!strcmp(output, "TRANSPORT=https\n") || !strcmp(output, "TRANSPORT=http\n")) return TRANSPORT_BACKEND;
    for (line = strtok(output, "\n"); line; line = strtok(NULL, "\n")) {
        size_t length = strlen(line);
        if (length && line[length - 1] == '\r') line[--length] = '\0';
        if (!strncmp(line, "SERVER=", 7) && !host[0] && length > 7 && length - 7 < size) {
            strcpy(host, line + 7);
        } else if (!strncmp(line, "PORT=", 5) && !port[0] && length > 5 && length - 5 < port_size) {
            strcpy(port, line + 5);
        } else {
            return TRANSPORT_INVALID;
        }
    }
    if (!host[0] || !isdigit((unsigned char)port[0])) return TRANSPORT_INVALID;
    for (end = host; *end; end++)
        if (!isalnum((unsigned char)*end) && !strchr(".-:", *end)) return TRANSPORT_INVALID;
    value = strtoul(port, &end, 10);
    return *end || value < 1 || value > 65535 ? TRANSPORT_INVALID : TRANSPORT_TCP;
}

static int exchange_tcp(const char *host, const char *port, const char *response_path)
{
    static struct agent_tcp tcp = { AGENT_INVALID, {0}, 0 };
    static char body[AGENT_FRAME_MAX + 1], response[AGENT_FRAME_MAX + 1];
    char report_path[1024];
    FILE *file;
    size_t size;
    int failed;

    snprintf(report_path, sizeof(report_path), "%s/report.json", runtime);
    file = fopen(report_path, "rb");
    if (!file) return -1;
    size = fread(body, 1, sizeof(body) - 1, file);
    failed = !feof(file) || ferror(file);
    fclose(file);
    if (failed) return -1;
    while (size && (body[size - 1] == '\n' || body[size - 1] == '\r')) size--;
    body[size] = '\0';
    if (agent_tcp_connect(&tcp, host, port, 30000)) return -1;
    failed = agent_tcp_exchange(&tcp, body, response, 30000);
    /* The server's idle timeout can be shorter than its report interval. */
    agent_tcp_close(&tcp);
    if (failed) return -1;
    file = fopen(response_path, "wb");
    if (!file) return -1;
    failed = fputs(response, file) == EOF;
    if (fclose(file)) failed = 1;
    return failed ? -1 : 0;
}

static int response_ready(const char *path)
{
#ifdef _WIN32
    struct _stat info;
    if (_stat(path, &info) || (info.st_mode & _S_IFMT) != _S_IFREG) return 0;
#else
    struct stat info;
    if (lstat(path, &info) || !S_ISREG(info.st_mode)) return 0;
#endif
    return info.st_size > 0 && info.st_size <= AGENT_FRAME_MAX;
}

static int exchange_backend(const char *path)
{
    if (unlink(path) && errno != ENOENT) return -1;
    if (run("exchange", NULL, NULL, 0) || !response_ready(path)) {
        unlink(path);
        return -1;
    }
    return 0;
}

int main(int argc, char **argv)
{
    char host[254], port[8], path[1024], output[2048];
    char tcp_target[sizeof(host) + sizeof(port) + sizeof("tcp://:")];
    unsigned backoff = 1;
    int i, once = 0, exit_code = 0;
    if (argc == 2 && !strcmp(argv[1], "--version"))
        return puts(AGENT_VERSION) < 0 ? 1 : 0;
    if (argc == 4 && !strcmp(argv[1], "--store")) return agent_store(argv[2], argv[3]) ? 1 : 0;
#ifdef __linux__
    if (argc >= 2 && !strcmp(argv[1], "--trigger")) {
        int fd, result;
        if (argc == 4 && !strcmp(argv[2], "--runtime") && argv[3][0] && strlen(argv[3]) < sizeof(runtime))
            strcpy(runtime, argv[3]);
        else if (argc != 2)
            return 2;
        umask(077);
        fd = open_runtime_directory(0);
        if (fd < 0) return 1;
        result = queue_report_trigger(fd);
        close(fd);
        return result ? 1 : 0;
    }
    if (argc == 3 && !strcmp(argv[1], "--read-imei")) {
        char imei[AGENT_IMEI_LENGTH + 1];
        if (signal(SIGINT, stop) == SIG_ERR || signal(SIGTERM, stop) == SIG_ERR ||
            signal(SIGHUP, stop) == SIG_ERR || agent_read_imei(argv[2], imei, &stopping)) return 1;
        return puts(imei) < 0 ? 1 : 0;
    }
    if (argc == 4 && !strcmp(argv[1], "--wgenc-decrypt")) {
        FILE *secret_f, *blob_f;
        unsigned char blob[8256], plain[8193];
        char secret[257];
        size_t secret_len, blob_len, plain_len;
        if (!(secret_f = fopen(argv[2], "rb")) || !(blob_f = fopen(argv[3], "rb")))
            return 1;
        secret_len = fread(secret, 1, sizeof(secret) - 1, secret_f);
        fclose(secret_f);
        secret[secret_len] = '\0';
        while (secret_len && (secret[secret_len - 1] == '\n' || secret[secret_len - 1] == '\r'))
            secret[--secret_len] = '\0';
        blob_len = fread(blob, 1, sizeof(blob), blob_f);
        fclose(blob_f);
        if (mp716_wgenc_decrypt(secret, blob, blob_len, plain, sizeof(plain) - 1, &plain_len) != 0)
            return 1;
        plain[plain_len] = '\0';
        if (fwrite(plain, 1, plain_len, stdout) != plain_len)
            return 1;
        return 0;
    }
#endif
    for (i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--once")) once = 1;
        else if (!strcmp(argv[i], "--backend") && i + 2 < argc) { interpreter = argv[++i]; backend = argv[++i]; }
        else if (!strcmp(argv[i], "--runtime") && i + 1 < argc && strlen(argv[i+1]) < sizeof(runtime)) strcpy(runtime, argv[++i]);
        else { fprintf(stderr, "usage: mp716-cloud-agent [--once] [--backend INTERPRETER SCRIPT] [--runtime DIR]\n"); return 2; }
    }
#ifdef _WIN32
    {
        WSADATA data;
        if (WSAStartup(MAKEWORD(2, 2), &data)) return 1;
        _mkdir(runtime);
    }
#else
    umask(077);
#ifdef __linux__
    runtime_fd = open_runtime_directory(1);
    if (runtime_fd < 0) return 1;
    {
        int lock = openat(runtime_fd, "agent.lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
        if (lock < 0 || flock(lock, LOCK_EX | LOCK_NB)) return 1;
        /* Keep the lock until process exit. */
    }
#else
    if (mkdir(runtime, 0700) && errno != EEXIST) return 1;
    {
        struct stat info;
        int lock;
        if (lstat(runtime, &info) || !S_ISDIR(info.st_mode) || info.st_uid != geteuid() || chmod(runtime, 0700)) return 1;
        snprintf(path, sizeof(path), "%s/agent.lock", runtime);
        lock = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
        if (lock < 0 || flock(lock, LOCK_EX | LOCK_NB)) return 1;
        /* Keep the lock until process exit. */
    }
#endif
    signal(SIGPIPE, SIG_IGN);
#endif
    signal(SIGTERM, stop);
    signal(SIGINT, stop);
    if (run("boot", NULL, NULL, 0)) fprintf(stderr, "agent: boot restoration failed; will retry health\n");
    while (!stopping) {
        unsigned next = 60;
        enum transport transport;
        const char *prepare_target = NULL;
#ifdef __linux__
        // A queued report before this attempt is fulfilled by this attempt.
        take_report_trigger();
#endif
        transport = endpoint(host, sizeof(host), port, sizeof(port));
        if (transport == TRANSPORT_INVALID) goto retry;
        if (transport == TRANSPORT_TCP) {
            snprintf(tcp_target, sizeof(tcp_target), "tcp://%s:%s", host, port);
            prepare_target = tcp_target;
        }
        if (run("prepare", prepare_target, output, sizeof(output))) goto retry;
        if (!strncmp(output, "DISABLED", 8)) { wait_seconds(30); if (once) break; continue; }
        if (strncmp(output, "OK", 2)) goto retry;
        snprintf(path, sizeof(path), "%s/response.json", runtime);
        if (transport == TRANSPORT_BACKEND) {
            if (exchange_backend(path)) goto retry;
        } else if (exchange_tcp(host, port, path)) {
            goto retry;
        }
        if (run("handle", path, output, sizeof(output))) goto retry;
        {
            char *p = strstr(output, "NEXT="), *end;
            unsigned long seconds;
            if (!p) goto retry;
            seconds = strtoul(p + 5, &end, 10);
            if (end == p + 5 || (*end && *end != '\n' && *end != '\r') || seconds > 86400) goto retry;
            next = (unsigned)seconds;
        }
        if (strstr(output, "RECONNECT=1")) next = 0;
        backoff = 1;
        if (once) break;
        wait_seconds(next);
        continue;
retry:
        fprintf(stderr, "agent: report/task failed; retry in %u seconds\n", backoff);
        if (once) { exit_code = 1; break; }
        wait_seconds(backoff);
        backoff = backoff >= 30 ? 60 : backoff * 2;
    }
#ifdef _WIN32
    WSACleanup();
#elif defined(__linux__)
    close(runtime_fd);
#endif
    return exit_code;
}
