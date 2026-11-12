/* The core spike's one-shot check (docs/design/core.md): a child raises SIGSEGV, and the parent
 * lists /data/var/dumper to show that the one-shot image's dumper wrote a core.
 *
 *   qnx-clang -O1 crashcheck.c -o crashcheck && qnx-mac run crashcheck
 */
#include <dirent.h>
#include <signal.h>
#include <stdio.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
int main(void) {
  pid_t p = fork();
  if (p == 0) { raise(SIGSEGV); _exit(0); }
  int st; waitpid(p, &st, 0);
  printf("child %d: signalled=%d sig=%d\n", p, WIFSIGNALED(st), WIFSIGNALED(st) ? WTERMSIG(st) : 0);
  DIR *d = opendir("/data/var/dumper");
  if (!d) { perror("/data/var/dumper"); return 1; }
  for (struct dirent *e; (e = readdir(d)); ) {
    char path[512]; struct stat s;
    snprintf(path, sizeof path, "/data/var/dumper/%s", e->d_name);
    if (e->d_name[0] != '.' && stat(path, &s) == 0) printf("%s %lld bytes\n", path, (long long)s.st_size);
  }
  return 0;
}
