// Portable macOS ARM64 launcher for standalone WebGPU-DOOM.app.
//
// Dynamically configures isolated per-user profile directories inside the
// current user's $HOME (never hardcoding a build machine's /Users/<name> path
// in Info.plist, and never touching ~/Library/Application Support/Firefox),
// attaches persistent session logging into
// ~/Library/Logs/WebGPU-DOOM/webgpu-doom.log (rotating the prior run to
// webgpu-doom.prev.log) when launched from Finder/LaunchServices or when
// WEBGPU_DOOM_LOG_FILE is set, and execv()s sibling Contents/MacOS/firefox
// in-place (preserving PID, LaunchServices bundle identity, and all CLI args).

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#ifndef WEBGPU_DOOM_VERSION
#define WEBGPU_DOOM_VERSION "unknown"
#endif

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

static int is_env_truthy(const char *name) {
  const char *v = getenv(name);
  if (!v || v[0] == '\0') {
    return 0;
  }
  if (strcmp(v, "0") == 0 || strcmp(v, "false") == 0 || strcmp(v, "FALSE") == 0) {
    return 0;
  }
  return 1;
}

static void write_all(int fd, const char *buf, size_t len) {
  size_t off = 0;
  while (off < len) {
    ssize_t w = write(fd, buf + off, len - off);
    if (w < 0) {
      if (errno == EINTR) {
        continue;
      }
      return;
    }
    if (w == 0) {
      return;
    }
    off += (size_t)w;
  }
}

static void clear_cloexec(int fd) {
  int flags = fcntl(fd, F_GETFD);
  if (flags != -1 && (flags & FD_CLOEXEC)) {
    (void)fcntl(fd, F_SETFD, flags & ~FD_CLOEXEC);
  }
}

// Attach file logging when launched from Finder/LaunchServices (where stderr
// is /dev/null or closed) or when WEBGPU_DOOM_LOG_FILE is explicitly set.
// Preserve caller-attached TTYs, pipes, sockets, and explicit file redirects
// so automated test harnesses keep reading stdout/stderr unchanged.
static int should_attach_file_log(const char *explicit_log_file) {
  if (is_env_truthy("WEBGPU_DOOM_NO_LOG")) {
    return 0;
  }
  if (explicit_log_file && explicit_log_file[0] != '\0') {
    return 1;
  }
  struct stat st;
  if (fstat(STDERR_FILENO, &st) != 0) {
    return 1;
  }
  if (isatty(STDERR_FILENO)) {
    return 0;
  }
  if (S_ISFIFO(st.st_mode) || S_ISREG(st.st_mode) || S_ISSOCK(st.st_mode)) {
    return 0;
  }
  if (S_ISCHR(st.st_mode)) {
    struct stat null_st;
    if (stat("/dev/null", &null_st) == 0 && st.st_rdev == null_st.st_rdev) {
      return 1;
    }
    return 0;
  }
  return 1;
}

static void make_prev_log_path(const char *log_path, char *prev_path, size_t prev_size) {
  size_t len = strlen(log_path);
  if (len > 4 && strcmp(log_path + len - 4, ".log") == 0) {
    (void)snprintf(prev_path, prev_size, "%.*s.prev.log", (int)(len - 4), log_path);
  } else {
    (void)snprintf(prev_path, prev_size, "%s.prev", log_path);
  }
}

static void derive_bundle_path(const char *exe_path, char *out, size_t out_size) {
  const char *marker = strstr(exe_path, "/Contents/MacOS/");
  if (marker) {
    size_t len = (size_t)(marker - exe_path);
    if (len > 0 && len < out_size) {
      memcpy(out, exe_path, len);
      out[len] = '\0';
      return;
    }
  }
  (void)snprintf(out, out_size, "%s", exe_path);
}

static void setup_persistent_logging(const char *home,
                                     const char *exe_path,
                                     int argc,
                                     char **argv) {
  const char *explicit_log = getenv("WEBGPU_DOOM_LOG_FILE");
  if (!should_attach_file_log(explicit_log)) {
    return;
  }

  char log_path[PATH_MAX];
  char prev_path[PATH_MAX];
  if (explicit_log && explicit_log[0] != '\0') {
    int n = snprintf(log_path, sizeof(log_path), "%s", explicit_log);
    if (n <= 0 || (size_t)n >= sizeof(log_path)) {
      return;
    }
    const char *slash = strrchr(log_path, '/');
    if (slash && slash > log_path) {
      char parent[PATH_MAX];
      size_t plen = (size_t)(slash - log_path);
      if (plen < sizeof(parent)) {
        memcpy(parent, log_path, plen);
        parent[plen] = '\0';
        (void)mkdir_p(parent, 0755);
      }
    }
    make_prev_log_path(log_path, prev_path, sizeof(prev_path));
  } else {
    if (!home || home[0] != '/') {
      return;
    }
    char log_dir[PATH_MAX];
    int dn = snprintf(log_dir, sizeof(log_dir), "%s/Library/Logs/WebGPU-DOOM", home);
    if (dn <= 0 || (size_t)dn >= sizeof(log_dir)) {
      return;
    }
    if (mkdir_p(log_dir, 0755) != 0) {
      return;
    }
    int ln = snprintf(log_path, sizeof(log_path), "%s/webgpu-doom.log", log_dir);
    int pn = snprintf(prev_path, sizeof(prev_path), "%s/webgpu-doom.prev.log", log_dir);
    if (ln <= 0 || (size_t)ln >= sizeof(log_path) || pn <= 0 || (size_t)pn >= sizeof(prev_path)) {
      return;
    }
  }

  // Rotate previous session log so crashes from the prior run remain preserved.
  struct stat existing_st;
  if (stat(log_path, &existing_st) == 0 && S_ISREG(existing_st.st_mode)) {
    (void)rename(log_path, prev_path);
  }

  // Open with O_APPEND (and FD_CLOEXEC cleared) so parent + GPU + content child
  // processes all append cleanly to the same log without overwriting each other.
  int log_fd = open(log_path, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0644);
  if (log_fd < 0) {
    return;
  }
  clear_cloexec(log_fd);

  char local_ts[64] = "unknown";
  char utc_ts[64] = "unknown";
  time_t now = time(NULL);
  struct tm local_tm;
  struct tm utc_tm;
  if (localtime_r(&now, &local_tm) != NULL) {
    (void)strftime(local_ts, sizeof(local_ts), "%Y-%m-%dT%H:%M:%S%z", &local_tm);
  }
  if (gmtime_r(&now, &utc_tm) != NULL) {
    (void)strftime(utc_ts, sizeof(utc_ts), "%Y-%m-%dT%H:%M:%SZ", &utc_tm);
  }

  char bundle_path[PATH_MAX];
  derive_bundle_path(exe_path, bundle_path, sizeof(bundle_path));
  const char *app_data = getenv("MOZ_APP_DATA");
  const char *local_app_data = getenv("MOZ_LOCAL_APP_DATA");

  char hdr[4096];
  int hlen = snprintf(
      hdr,
      sizeof(hdr),
      "=== WebGPU-DOOM session start ===\n"
      "timestamp:          %s (%s)\n"
      "version:            %s\n"
      "pid:                %ld\n"
      "bundle:             %s\n"
      "executable:         %s\n"
      "log_file:           %s\n"
      "prev_log_file:      %s\n"
      "MOZ_APP_DATA:       %s\n"
      "MOZ_LOCAL_APP_DATA: %s\n"
      "args:",
      local_ts,
      utc_ts,
      WEBGPU_DOOM_VERSION,
      (long)getpid(),
      bundle_path,
      exe_path,
      log_path,
      prev_path,
      (app_data && app_data[0]) ? app_data : "(unset)",
      (local_app_data && local_app_data[0]) ? local_app_data : "(unset)");
  if (hlen > 0) {
    size_t write_len = (size_t)hlen < sizeof(hdr) ? (size_t)hlen : sizeof(hdr) - 1;
    write_all(log_fd, hdr, write_len);
  }
  for (int i = 0; i < argc; i++) {
    write_all(log_fd, " ", 1);
    if (argv[i]) {
      write_all(log_fd, argv[i], strlen(argv[i]));
    }
  }
  static const char kHdrEnd[] = "\n=================================\n";
  write_all(log_fd, kHdrEnd, sizeof(kHdrEnd) - 1);

  if (log_fd != STDOUT_FILENO) {
    (void)dup2(log_fd, STDOUT_FILENO);
  }
  if (log_fd != STDERR_FILENO) {
    (void)dup2(log_fd, STDERR_FILENO);
  }
  clear_cloexec(STDOUT_FILENO);
  clear_cloexec(STDERR_FILENO);
  if (log_fd != STDOUT_FILENO && log_fd != STDERR_FILENO) {
    close(log_fd);
  }
  (void)setenv("WEBGPU_DOOM_ACTIVE_LOG_FILE", log_path, 1);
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
  ensure_env_default("MOZ_REMOTE_SETTINGS_DISABLED", "1");

  char raw_exe[PATH_MAX];
  uint32_t raw_size = sizeof(raw_exe);
  if (_NSGetExecutablePath(raw_exe, &raw_size) != 0) {
    fprintf(stderr, "webgpu-doom: _NSGetExecutablePath failed\n");
    return 1;
  }

  char resolved_exe[PATH_MAX];
  const char *exe_path = realpath(raw_exe, resolved_exe) ? resolved_exe : raw_exe;

  setup_persistent_logging(home, exe_path, argc, argv);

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
