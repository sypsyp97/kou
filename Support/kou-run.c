// Keep child process groups tied to the app's lifetime.
#include <errno.h>
#include <signal.h>
#include <stdlib.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <sys/event.h>
#endif

static volatile sig_atomic_t stop_signal;
static volatile sig_atomic_t child_pid;
static void stop(int sig) { stop_signal = sig; }
static void begin_capture(int sig) { (void)sig; if (child_pid > 0) kill(-child_pid, SIGUSR1); }
static void child_changed(int sig) { (void)sig; }
// Deadlines use the clock, not loop counts: a loaded machine can oversleep each interval.
static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

int main(int argc, char **argv) {
    if (argc < 2) return 64;
    pid_t owner = getppid();
    struct sigaction action = {0};
    action.sa_handler = stop;
    sigaction(SIGTERM, &action, NULL);
    sigaction(SIGINT, &action, NULL);
    sigaction(SIGHUP, &action, NULL);
    action.sa_handler = begin_capture;
    sigaction(SIGUSR1, &action, NULL);
    action.sa_handler = child_changed;
    sigaction(SIGCHLD, &action, NULL);

#ifdef __APPLE__
    sigset_t watched, empty;
    sigemptyset(&watched);
    sigaddset(&watched, SIGTERM);
    sigaddset(&watched, SIGINT);
    sigaddset(&watched, SIGHUP);
    sigaddset(&watched, SIGUSR1);
    sigaddset(&watched, SIGCHLD);
    sigemptyset(&empty);
    // Block watched signals in the parent so kqueue receives every edge without races.
    sigprocmask(SIG_BLOCK, &watched, NULL);
#endif

    pid_t child = fork();
    if (child < 0) return 71;
    if (child == 0) {
#ifdef __APPLE__
        sigprocmask(SIG_SETMASK, &empty, NULL);
#endif
        if (setsid() < 0) _exit(71);
        signal(SIGTERM, SIG_DFL);
        signal(SIGINT, SIG_DFL);
        signal(SIGHUP, SIG_DFL);
        signal(SIGUSR1, SIG_DFL);
        signal(SIGCHLD, SIG_DFL);
        execvp(argv[1], argv + 1);
        _exit(127);
    }
    child_pid = child;
    int status = 0;
    double kill_at = 0;
    struct timespec interval = {0, 100000000};

#ifdef __APPLE__
    int kq = kqueue();
    if (kq >= 0) {
        struct kevent changes[7];
        int nchanges = 0;
        int owner_watched = 0;
        EV_SET(&changes[nchanges++], (uintptr_t)child, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, NULL);
        EV_SET(&changes[nchanges++], SIGTERM, EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
        EV_SET(&changes[nchanges++], SIGINT, EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
        EV_SET(&changes[nchanges++], SIGHUP, EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
        EV_SET(&changes[nchanges++], SIGUSR1, EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
        EV_SET(&changes[nchanges++], SIGCHLD, EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
        (void)kevent(kq, changes, nchanges, NULL, 0, NULL);

        // Watch parent exit when permitted (same UID); otherwise fall back to periodic ppid check.
        if (owner > 1) {
            struct kevent owner_ev;
            EV_SET(&owner_ev, (uintptr_t)owner, EVFILT_PROC, EV_ADD | EV_ONESHOT | EV_RECEIPT, NOTE_EXIT, 0, NULL);
            struct kevent receipt;
            if (kevent(kq, &owner_ev, 1, &receipt, 1, NULL) == 1 && (receipt.flags & EV_ERROR) && receipt.data == 0) {
                owner_watched = 1;
            }
        }

        int owner_dead = (getppid() != owner);
        while (1) {
            pid_t result = waitpid(child, &status, WNOHANG);
            if (result == child) break;
            if (result < 0 && errno != EINTR) { close(kq); return 71; }
            if (owner_dead || getppid() != owner || stop_signal) {
                if (kill_at == 0) { kill(-child, SIGTERM); kill_at = now() + 2.5; }
                else if (now() >= kill_at) kill(-child, SIGKILL);
            }
            struct timespec ts;
            struct timespec *timeout = NULL;
            if (kill_at > 0) {
                double rem = kill_at - now();
                if (rem <= 0) {
                    ts = interval;
                } else {
                    ts.tv_sec = (time_t)rem;
                    ts.tv_nsec = (long)((rem - (double)ts.tv_sec) * 1e9);
                    if (ts.tv_nsec < 0) ts.tv_nsec = 0;
                    if (ts.tv_nsec >= 1000000000L) { ts.tv_sec += 1; ts.tv_nsec -= 1000000000L; }
                }
                timeout = &ts;
            } else if (!owner_watched) {
                ts = interval;
                timeout = &ts;
            }
            struct kevent events[8];
            int n = kevent(kq, NULL, 0, events, 8, timeout);
            if (n < 0 && errno != EINTR) { close(kq); return 71; }
            for (int i = 0; i < n; i++) {
                if (events[i].filter == EVFILT_SIGNAL) {
                    int sig = (int)events[i].ident;
                    if (sig == SIGUSR1) {
                        if (child_pid > 0) kill(-child_pid, SIGUSR1);
                    } else if (sig == SIGTERM || sig == SIGINT || sig == SIGHUP) {
                        stop_signal = sig;
                    }
                } else if (events[i].filter == EVFILT_PROC && (pid_t)events[i].ident == owner) {
                    owner_dead = 1;
                }
            }
        }
        close(kq);
    } else {
        sigprocmask(SIG_SETMASK, &empty, NULL);
        while (1) {
            pid_t result = waitpid(child, &status, WNOHANG);
            if (result == child) break;
            if (result < 0 && errno != EINTR) return 71;
            if (getppid() != owner || stop_signal) {
                if (kill_at == 0) { kill(-child, SIGTERM); kill_at = now() + 2.5; }
                else if (now() >= kill_at) kill(-child, SIGKILL);
            }
            nanosleep(&interval, NULL);
        }
    }
#else
    while (1) {
        pid_t result = waitpid(child, &status, WNOHANG);
        if (result == child) break;
        if (result < 0 && errno != EINTR) return 71;
        if (getppid() != owner || stop_signal) {
            if (kill_at == 0) { kill(-child, SIGTERM); kill_at = now() + 2.5; }
            else if (now() >= kill_at) kill(-child, SIGKILL);
        }
        nanosleep(&interval, NULL);
    }
#endif

    // A shell can exit before its descendants. Do not leave those behind.
    kill(-child, SIGTERM);
    for (double end = now() + 1.0; now() < end && kill(-child, 0) == 0;) nanosleep(&interval, NULL);
    kill(-child, SIGKILL);
    // A successful signal does not mean the kernel has drained the group.
    while (1) {
        if (kill(-child, 0) < 0 && errno == ESRCH) break;
        nanosleep(&interval, NULL);
    }
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    return WIFSIGNALED(status) ? 128 + WTERMSIG(status) : 70;
}
