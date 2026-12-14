// One local focus change from an interactive Bash or fish session.
// No shell text, environment strings or caller-supplied IDs go on the wire.
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc != 2) return 1;
    const char *event;
    if (!strcmp(argv[1], "IN")) event = "ENTER\n";
    else if (!strcmp(argv[1], "OUT")) event = "LEAVE\n";
    else return 1;

    const char *home = getenv("HOME");
    if (!home || home[0] != '/') return 1;
    struct sockaddr_un addr = {.sun_family = AF_UNIX, .sun_len = sizeof(addr)};
    int n = snprintf(addr.sun_path, sizeof(addr.sun_path),
                     "%s/Library/Caches/io.github.tiancheng92.inputmethod.aime/Shell", home);
    if (n <= 0 || (size_t)n + sizeof("/focus.sock") > sizeof(addr.sun_path)) return 1;
    struct stat info;
    if (lstat(addr.sun_path, &info) || !S_ISDIR(info.st_mode) ||
        info.st_uid != getuid() || (info.st_mode & 0077)) return 1;
    memcpy(addr.sun_path + n, "/focus.sock", sizeof("/focus.sock"));
    if (lstat(addr.sun_path, &info) || !S_ISSOCK(info.st_mode) || info.st_uid != getuid()) return 1;

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    int value = 1;
    if (fd < 0 || fcntl(fd, F_SETFL, O_NONBLOCK) == -1 ||
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &value, sizeof(value)) ||
        connect(fd, (struct sockaddr *)&addr, sizeof(addr))) return 1;
    uid_t uid;
    gid_t gid;
    if (getpeereid(fd, &uid, &gid) || uid != getuid() || send(fd, event, 6, 0) != 6) return 1;

    // AIME uses the live peer's process ancestry to identify the terminal.
    // It closes after one report. Never wait indefinitely on a stalled IME.
    struct pollfd peer = {.fd = fd, .events = POLLIN};
    return poll(&peer, 1, 20) > 0 ? 0 : 1;
}
