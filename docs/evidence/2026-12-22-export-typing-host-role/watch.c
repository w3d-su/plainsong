// Watch one test host. Log its scheduling role, and optionally hold it at a given role.
// usage: watch <absolute executable path> <role or -1> <timeout seconds>
#include <errno.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>
static double now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6; }
static pid_t find(const char *path) {
    static pid_t pids[8192];
    int n = proc_listallpids(pids, sizeof pids);
    char p[PROC_PIDPATHINFO_MAXSIZE];
    for (int i = 0; i < n; i++)
        if (proc_pidpath(pids[i], p, sizeof p) > 0 && !strcmp(p, path)) return pids[i];
    return 0;
}
int main(int c, char **v) {
    if (c != 4) return 2;
    int want = atoi(v[2]);
    double end = now() + atof(v[3]) * 1000;
    pid_t pid = 0;
    while (!(pid = find(v[1]))) { if (now() > end) { printf("missing\n"); return 1; } usleep(20000); }
    double start = now();
    int last = -99, sets = 0;
    while (now() < end) {
        errno = 0;
        int role = getpriority(6, (id_t)pid);
        if (errno == ESRCH || kill(pid, 0)) break;
        if (role != last) { printf("role %d at %.0f ms\n", role, now() - start); last = role; }
        if (want >= 0 && role != want) {
            if (setpriority(6, (id_t)pid, want)) { printf("set failed %s\n", strerror(errno)); return 1; }
            sets++;
        }
        usleep(25000);
    }
    printf("pid %d sets %d final %d\n", pid, sets, last);
    return 0;
}
