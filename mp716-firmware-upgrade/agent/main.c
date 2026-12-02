#define _POSIX_C_SOURCE 200809L
#include "agent.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
#include <errno.h>
#include <ctype.h>
#include <fcntl.h>
#ifdef _WIN32
#include <windows.h>
#include <io.h>
#include <process.h>
#include <direct.h>
#define dup _dup
#define dup2 _dup2
#define close _close
#define fileno _fileno
#else
#include <unistd.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <sys/file.h>
#include <sys/select.h>
#endif

static volatile sig_atomic_t stopping;
static const char *interpreter = "/usr/bin/ucode";
static const char *backend = "/usr/share/mp716/cloud-report.uc";
static char runtime[768] = "/tmp/mp716-cloud";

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
        if (!feof(file)) rc = -1;
    }
    fclose(file);
    return rc;
}

static void wait_seconds(unsigned seconds)
{
    uint64_t deadline = agent_now_ms() + (uint64_t)seconds * 1000;
    uint64_t health = agent_now_ms() + 30000;
    while (!stopping && agent_now_ms() < deadline) {
        if (agent_now_ms() >= health) {
            if (run("health", NULL, NULL, 0)) fprintf(stderr, "agent: health task failed\n");
            health = agent_now_ms() + 30000;
        }
        pause_ms(100);
    }
}

static int endpoint(char *host, size_t size, char *port, size_t port_size)
{
    char output[2048], *line;
    unsigned long value;
    char *end;
    if (run("endpoint", NULL, output, sizeof(output))) return -1;
    host[0] = port[0] = '\0';
    for (line = strtok(output, "\n"); line; line = strtok(NULL, "\n")) {
        size_t length = strlen(line);
        if (length && line[length - 1] == '\r') line[length - 1] = '\0';
        if (!strncmp(line, "SERVER=", 7)) snprintf(host, size, "%s", line + 7);
        if (!strncmp(line, "PORT=", 5)) snprintf(port, port_size, "%s", line + 5);
    }
    if (!host[0] || !port[0]) return -1;
    for (end = host; *end; end++) if (!isalnum((unsigned char)*end) && !strchr(".-:", *end)) return -1;
    value = strtoul(port, &end, 10);
    return *end || value < 1 || value > 65535 ? -1 : 0;
}

int main(int argc, char **argv)
{
    struct agent_tcp tcp = { AGENT_INVALID, {0}, 0 };
    static char body[AGENT_FRAME_MAX + 1], response[AGENT_FRAME_MAX + 1];
    char host[254], port[8], old_host[254] = "", old_port[8] = "", path[1024], output[2048];
    unsigned backoff = 1;
    int i, once = 0, exit_code = 0;
    if (argc == 4 && !strcmp(argv[1], "--store")) return agent_store(argv[2], argv[3]) ? 1 : 0;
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
    signal(SIGPIPE, SIG_IGN);
#endif
    signal(SIGTERM, stop);
    signal(SIGINT, stop);
    if (run("boot", NULL, NULL, 0)) fprintf(stderr, "agent: boot restoration failed; will retry health\n");
    while (!stopping) {
        FILE *file;
        size_t size;
        unsigned next = 60;
        if (endpoint(host, sizeof(host), port, sizeof(port))) goto retry;
        if (strcmp(host, old_host) || strcmp(port, old_port)) {
            agent_tcp_close(&tcp);
            strcpy(old_host, host); strcpy(old_port, port);
        }
        if (run("prepare", NULL, output, sizeof(output))) goto retry;
        if (!strncmp(output, "DISABLED", 8)) { agent_tcp_close(&tcp); wait_seconds(30); if (once) break; continue; }
        if (strncmp(output, "OK", 2)) goto retry;
        snprintf(path, sizeof(path), "%s/report.json", runtime);
        file = fopen(path, "rb");
        if (!file) goto retry;
        size = fread(body, 1, sizeof(body) - 1, file);
        if (!feof(file)) { fclose(file); goto retry; }
        fclose(file);
        while (size && (body[size-1] == '\n' || body[size-1] == '\r')) size--;
        body[size] = '\0';
        if (tcp.fd == AGENT_INVALID && agent_tcp_connect(&tcp, host, port, 30000)) goto retry;
        if (agent_tcp_exchange(&tcp, body, response, 30000)) goto retry;
        snprintf(path, sizeof(path), "%s/response.json", runtime);
        file = fopen(path, "wb");
        if (!file) goto retry;
        {
            int failed = fputs(response, file) == EOF;
            if (fclose(file)) failed = 1;
            if (failed) goto retry;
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
        if (strstr(output, "RECONNECT=1")) { agent_tcp_close(&tcp); next = 0; }
        backoff = 1;
        if (once) break;
        wait_seconds(next);
        continue;
retry:
        agent_tcp_close(&tcp);
        fprintf(stderr, "agent: report/task failed; retry in %u seconds\n", backoff);
        if (once) { exit_code = 1; break; }
        wait_seconds(backoff);
        backoff = backoff >= 30 ? 60 : backoff * 2;
    }
    agent_tcp_close(&tcp);
#ifdef _WIN32
    WSACleanup();
#endif
    return exit_code;
}
