#include "ChatPTY.h"
#include <util.h>
#include <unistd.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <errno.h>

// Everything after fork is async-signal-safe. In particular, no Swift/Foundation
// allocation or Process machinery runs in a multithreaded app's child.
pid_t pulsar_chat_spawn(int *master, const char *executable, char *const argv[], char *const env[], const char *cwd) {
    struct winsize size = { .ws_row = 40, .ws_col = 160 };
    pid_t pid = forkpty(master, NULL, NULL, &size);
    if (pid == 0) {
        signal(SIGPIPE, SIG_DFL);
        signal(SIGINT, SIG_DFL);
        signal(SIGTERM, SIG_DFL);
        signal(SIGHUP, SIG_DFL);
        if (chdir(cwd) != 0) _exit(126);
        execve(executable, argv, env);
        _exit(127);
    }
    if (pid > 0) fcntl(*master, F_SETFD, FD_CLOEXEC);
    return pid;
}

// Leave the child waitable until Swift takes its lifecycle lock, so a stop or
// delayed kill can never signal a PID that the OS has already reused.
int pulsar_chat_wait_exit(pid_t pid) {
    siginfo_t info;
    int result;
    do { result = waitid(P_PID, (id_t)pid, &info, WEXITED | WNOWAIT); } while (result < 0 && errno == EINTR);
    return result;
}
