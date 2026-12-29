// Portable macOS ARM64 launcher for standalone WebGPU-DOOM.app.
//
// Dynamically configures isolated per-user profile directories inside the
// current user's $HOME (never hardcoding a build machine's /Users/<name> path
// in Info.plist, and never touching ~/Library/Application Support/Firefox),
// then execv()s sibling Contents/MacOS/firefox in-place (preserving PID,
// LaunchServices bundle identity, and all CLI arguments).

#include <errno.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int mkdir_p(const char *path, mode_t mode) {
  char buf[PATH_MAX];
  size_t len = strlen(path);
  if (len == 0 || len >= sizeof(buf)) {
    return -1;
  }
  memcpy(buf, path, len + 1);
  while (len > 1 && buf[len - 1] == '/') {
    buf[--len] = '\0';
  }
  for (char *p = buf + 1; *p; p++) {
    if (*p == '/') {
      *p = '\0';
      if (mkdir(buf, 0755) != 0 && errno != EEXIST) {
        return -1;
      }
      *p = '/';
    }
  }
  if (mkdir(buf, mode) != 0 && errno != EEXIST) {
    return -1;
  }
  return 0;
}

static const char *resolve_home(void) {
  const char *home = getenv("HOME");
  if (home && home[0] == '/') {
    return home;
  }
  struct passwd *pw = getpwuid(getuid());
  if (pw && pw->pw_dir && pw->pw_dir[0] == '/') {
    return pw->pw_dir;
  }
  return NULL;
}

static void ensure_env_dir(const char *env_name, const char *home, const char *rel_path) {
  const char *existing = getenv(env_name);
  if (existing && existing[0] != '\0') {
    (void)mkdir_p(existing, 0700);
    return;
  }
  if (!home) {
    return;
  }
  char full[PATH_MAX];
  int n = snprintf(full, sizeof(full), "%s/%s", home, rel_path);
  if (n > 0 && (size_t)n < sizeof(full)) {
    (void)mkdir_p(full, 0700);
    (void)setenv(env_name, full, 1);
  }
}

static void ensure_env_default(const char *env_name, const char *default_val) {
  const char *existing = getenv(env_name);
  if (existing && existing[0] != '\0') {
    return;
  }
  (void)setenv(env_name, default_val, 1);
}

int main(int argc, char **argv) {
  const char *home = resolve_home();
  ensure_env_dir("MOZ_APP_DATA", home, "Library/Application Support/WebGPU-DOOM");
  ensure_env_dir("MOZ_LOCAL_APP_DATA", home, "Library/Caches/WebGPU-DOOM");
  // Keep one stable per-user profile regardless of app bundle path (mounted .dmg,
  // ~/Downloads, /Applications, or macOS App Translocation randomized mounts),
  // isolate our CFMessagePort remoting name from Firefox/Nightly, and allow
  // seamless upgrades/downgrades between WebGPU-DOOM releases without triggering
  // Firefox's dedicated-profile or downgrade modal dialogs.
  ensure_env_default("MOZ_LEGACY_PROFILES", "1");
  ensure_env_default("MOZ_ALLOW_DOWNGRADE", "1");
  ensure_env_default("MOZ_APP_REMOTINGNAME", "webgpu-doom");

  char raw_exe[PATH_MAX];
  uint32_t raw_size = sizeof(raw_exe);
  if (_NSGetExecutablePath(raw_exe, &raw_size) != 0) {
    fprintf(stderr, "webgpu-doom: _NSGetExecutablePath failed\n");
    return 1;
  }

  char resolved_exe[PATH_MAX];
  const char *exe_path = realpath(raw_exe, resolved_exe) ? resolved_exe : raw_exe;

  char firefox_path[PATH_MAX];
  const char *last_slash = strrchr(exe_path, '/');
  if (!last_slash) {
    fprintf(stderr, "webgpu-doom: invalid executable path: %s\n", exe_path);
    return 1;
  }
  size_t dir_len = (size_t)(last_slash - exe_path);
  if (dir_len + sizeof("/firefox") > sizeof(firefox_path)) {
    fprintf(stderr, "webgpu-doom: executable path too long\n");
    return 1;
  }
  memcpy(firefox_path, exe_path, dir_len);
  memcpy(firefox_path + dir_len, "/firefox", sizeof("/firefox"));

  char **new_argv = (char **)calloc((size_t)argc + 1, sizeof(char *));
  if (!new_argv) {
    perror("webgpu-doom: calloc");
    return 1;
  }
  int out_argc = 0;
  new_argv[out_argc++] = firefox_path;
  for (int i = 1; i < argc; i++) {
    // Strip legacy macOS LaunchServices/Finder Process Serial Number flags.
    if (strncmp(argv[i], "-psn_", 5) == 0) {
      continue;
    }
    new_argv[out_argc++] = argv[i];
  }
  new_argv[out_argc] = NULL;

  execv(firefox_path, new_argv);
  fprintf(stderr, "webgpu-doom: execv(%s) failed: %s\n", firefox_path, strerror(errno));
  free(new_argv);
  return 127;
}
