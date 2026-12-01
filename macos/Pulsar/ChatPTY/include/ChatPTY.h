#ifndef PULSAR_CHAT_PTY_H
#define PULSAR_CHAT_PTY_H
#include <sys/types.h>
pid_t pulsar_chat_spawn(int *master, const char *executable, char *const argv[], char *const env[], const char *cwd);
int pulsar_chat_wait_exit(pid_t pid);
#endif
