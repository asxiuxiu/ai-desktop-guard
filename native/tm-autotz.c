#include <dlfcn.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

static void sleep_ms(long ms) {
  struct timespec ts = { ms / 1000, (ms % 1000) * 1000000L };
  nanosleep(&ts, NULL);
}

int main(int argc, char **argv) {
  void *lib = dlopen("/System/Library/PrivateFrameworks/CoreTime.framework/CoreTime", RTLD_LAZY);
  if (!lib) {
    fprintf(stderr, "无法加载 CoreTime：%s\n", dlerror());
    return 2;
  }
  bool (*isEnabled)(void) = dlsym(lib, "TMIsAutomaticTimeZoneEnabled");
  void (*setEnabled)(bool) = dlsym(lib, "TMSetAutomaticTimeZoneEnabled");
  if (!isEnabled || !setEnabled) {
    fprintf(stderr, "CoreTime 自动时区接口不可用\n");
    return 3;
  }
  bool change = false;
  bool target = false;
  if (argc > 1 && strcmp(argv[1], "off") == 0) {
    change = true;
    target = false;
  } else if (argc > 1 && strcmp(argv[1], "on") == 0) {
    change = true;
    target = true;
  } else if (argc > 1) {
    fprintf(stderr, "用法：tm-autotz [on|off]\n");
    return 4;
  }
  if (change) {
    setEnabled(target);
    for (int i = 0; i < 40 && isEnabled() != target; i++) sleep_ms(50);
    if (isEnabled() != target) {
      fprintf(stderr, "自动时区状态修改失败\n");
      return 5;
    }
  }
  printf("%s\n", isEnabled() ? "on" : "off");
  return 0;
}
