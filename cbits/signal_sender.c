/* Async-signal-safe SIGTERM sender capture.
 *
 * Installs a SA_SIGINFO handler that records the sending process's pid and
 * uid into a pipe, so the Haskell side can log who sent SIGTERM before the
 * process dies under the default disposition. */

#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>

typedef struct {
  int32_t signo;
  int32_t pid;
  uint32_t uid;
} seal_signal_msg;

static int seal_sigterm_fd = -1;

static void seal_sigterm_handler(int signo, siginfo_t *info, void *ucontext) {
  (void)ucontext;
  int saved_errno = errno;
  seal_signal_msg msg;
  msg.signo = signo;
  msg.pid = info ? (int32_t)info->si_pid : 0;
  msg.uid = info ? (uint32_t)info->si_uid : 0;
  if (seal_sigterm_fd >= 0) {
    ssize_t ignored = write(seal_sigterm_fd, &msg, sizeof msg);
    (void)ignored;
  }
  errno = saved_errno;
}

int seal_install_sigterm_reporter(int fd) {
  seal_sigterm_fd = fd;
  struct sigaction sa;
  memset(&sa, 0, sizeof sa);
  sa.sa_sigaction = seal_sigterm_handler;
  sigemptyset(&sa.sa_mask);
  sa.sa_flags = SA_SIGINFO | SA_RESTART;
  return sigaction(SIGTERM, &sa, NULL);
}

int seal_reset_sigterm_default(void) {
  struct sigaction sa;
  memset(&sa, 0, sizeof sa);
  sa.sa_handler = SIG_DFL;
  sigemptyset(&sa.sa_mask);
  sa.sa_flags = 0;
  return sigaction(SIGTERM, &sa, NULL);
}
