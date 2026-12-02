#include "webkit_profile_storage.h"

#include <dirent.h>
#include <fcntl.h>
#include <glib.h>
#include <linux/openat2.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/sysmacros.h>
#include <unistd.h>
#include <webkit2/webkit2.h>

#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <memory>
#include <utility>

namespace {
constexpr char kProfiles[] = "webkit-profiles-v1";

class Fd {
public:
  explicit Fd(int fd) : fd_(fd) {}
  Fd(Fd &&other) noexcept : fd_(std::exchange(other.fd_, -1)) {}
  Fd(const Fd &) = delete;
  ~Fd() {
    const auto error = errno;
    if (fd_ >= 0)
      close(fd_);
    errno = error;
  }
  int get() const { return fd_; }
  explicit operator bool() const { return fd_ >= 0; }

private:
  int fd_;
};

#if defined(__aarch64__)
constexpr char kEngine[] =
    "/usr/lib/aarch64-linux-gnu/libwebkit2gtk-4.1.so.0.21.10";

bool IsMappedEngine(const struct stat &identity) {
  const auto address = reinterpret_cast<uintptr_t>(&webkit_get_major_version);
  std::ifstream maps("/proc/self/maps");
  for (std::string line; std::getline(maps, line);) {
    unsigned long long begin, end, inode;
    unsigned int major_number, minor_number;
    if (sscanf(line.c_str(), "%llx-%llx %*s %*x %x:%x %llu", &begin, &end,
               &major_number, &minor_number, &inode) == 5 &&
        begin <= address && address < end) {
      return inode == identity.st_ino &&
             makedev(major_number, minor_number) == identity.st_dev;
    }
  }
  return false;
}

bool MatchesInstalledFile(const char *path, const char *expected,
                          bool engine = false) {
  Fd fd(open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK));
  struct stat identity;
  if (!fd || fstat(fd.get(), &identity) != 0 || !S_ISREG(identity.st_mode) ||
      identity.st_uid != 0 || (identity.st_mode & (S_IWGRP | S_IWOTH)) ||
      (engine && !IsMappedEngine(identity))) {
    return false;
  }
  g_autoptr(GChecksum) checksum = g_checksum_new(G_CHECKSUM_SHA256);
  guchar buffer[65536];
  for (;;) {
    const auto count = read(fd.get(), buffer, sizeof(buffer));
    if (count < 0 && errno == EINTR)
      continue;
    if (count < 0)
      return false;
    if (count == 0)
      break;
    g_checksum_update(checksum, buffer, count);
  }
  return strcmp(g_checksum_get_string(checksum), expected) == 0;
}
#endif

bool Valid(const std::string &space, const std::string &profile) {
  return !space.empty() && space != "." && space != ".." &&
         space.find('/') == std::string::npos &&
         space.find('\0') == std::string::npos && profile.size() == 32 &&
         profile.find_first_not_of("0123456789abcdef") == std::string::npos &&
         profile != "00000000000000000000000000000000";
}

Fd DirectoryAt(int parent, const char *name, bool create = false) {
  if (create && mkdirat(parent, name, 0700) == -1 && errno != EEXIST) {
    return Fd(-1);
  }
  struct open_how how = {};
  how.flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC;
  // Do not enter symbolic links or nested mounts, even if they are inside a
  // directory previously created by Liber.
  how.resolve = RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS | RESOLVE_NO_XDEV;
  return Fd(
      static_cast<int>(syscall(SYS_openat2, parent, name, &how, sizeof(how))));
}

Fd ProfilesDirectory(const std::string &root, const std::string &space,
                     bool create) {
  Fd installation(
      open(root.c_str(), O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW));
  if (!installation)
    return Fd(-1);
  auto spaces = DirectoryAt(installation.get(), "spaces");
  if (!spaces)
    return Fd(-1);
  auto owner = DirectoryAt(spaces.get(), space.c_str());
  if (!owner)
    return Fd(-1);
  return DirectoryAt(owner.get(), kProfiles, create);
}

bool RemoveTree(int parent, const char *name) {
  auto folder = DirectoryAt(parent, name);
  if (!folder)
    return errno == ENOENT;
  const int fd = fcntl(folder.get(), F_DUPFD_CLOEXEC, 0);
  if (fd == -1)
    return false;
  DIR *directory = fdopendir(fd);
  if (!directory) {
    close(fd);
    return false;
  }
  const auto close_entries = [](DIR *entries) { closedir(entries); };
  const std::unique_ptr<DIR, decltype(close_entries)> entries(directory,
                                                              close_entries);
  for (;;) {
    errno = 0;
    auto *entry = readdir(entries.get());
    if (!entry) {
      if (errno != 0)
        return false;
      break;
    }
    const auto *child = entry->d_name;
    if (strcmp(child, ".") == 0 || strcmp(child, "..") == 0)
      continue;
    struct stat item;
    if (fstatat(folder.get(), child, &item, AT_SYMLINK_NOFOLLOW) != 0) {
      return false;
    }
    if (S_ISDIR(item.st_mode)) {
      if (!RemoveTree(folder.get(), child))
        return false;
    } else if (unlinkat(folder.get(), child, 0) != 0) {
      return false;
    }
  }
  return unlinkat(parent, name, AT_REMOVEDIR) == 0;
}
} // namespace

bool QualifiedWebKitProfileRuntime() {
#if defined(__aarch64__)
  if (geteuid() == 0 || access("/.flatpak-info", F_OK) == 0 || g_getenv("SNAP"))
    return false;
  g_auto(GStrv) variables = g_listenv();
  for (auto it = variables; *it; ++it) {
    if (g_str_has_prefix(*it, "WEBKIT_") || g_str_has_prefix(*it, "LD_"))
      return false;
  }
  const auto bus = "/run/user/" + std::to_string(geteuid()) + "/bus";
  if (const auto *address = g_getenv("DBUS_SESSION_BUS_ADDRESS");
      address && address != "unix:path=" + bus) {
    return false;
  }
  std::ifstream release("/usr/lib/os-release");
  bool ubuntu = false, audited_release = false;
  for (std::string line; std::getline(release, line);) {
    ubuntu |= line == "ID=ubuntu";
    audited_release |= line == "VERSION_ID=\"26.04\"";
  }
  // Ubuntu arm64 2.52.6-0ubuntu0.26.04.2 (Launchpad 33918822). Hashes bind
  // the mapped engine, installed helpers and launch wrappers to the audited
  // startup and replacement path, not just to the public WebKit ABI version.
  return ubuntu && audited_release &&
         MatchesInstalledFile(
             kEngine,
             "59e0646e30645353385654524b67cc8f27131eed7c1483f38594b16ecf7cfb66",
             true) &&
         MatchesInstalledFile(
             "/usr/lib/aarch64-linux-gnu/webkit2gtk-4.1/WebKitNetworkProcess",
             "0e73055eea6638a0f44bcd8b2800a0b5753905ebd392e37829f77403fa9f8b3"
             "4") &&
         MatchesInstalledFile(
             "/usr/lib/aarch64-linux-gnu/webkit2gtk-4.1/WebKitWebProcess",
             "834fbe37dc197cd3993df0bf485c1db53c87028c8a283bb17073121f6e11b66"
             "f") &&
         MatchesInstalledFile(
             "/usr/lib/aarch64-linux-gnu/webkit2gtk-4.1/WebKitGPUProcess",
             "6daba961927fe3d478ae9cd2278fe4f35eb4e7aac56957f1e327ec446a534b6"
             "a") &&
         MatchesInstalledFile("/usr/bin/bwrap",
                              "cf5b710ff9c799104c10c011266952441910479fefd4e660"
                              "cba45bb9fc5a716f") &&
         MatchesInstalledFile("/usr/bin/xdg-dbus-proxy",
                              "b3324f0b3fa98a1daf05a232584b5dbdaae878921676c10b"
                              "6734fde720a2509f");
#else
  return false;
#endif
}

std::string OpenWebKitProfileDirectory(const std::string &root,
                                       const std::string &space,
                                       const std::string &profile) {
  if (!Valid(space, profile))
    return {};
  auto profiles = ProfilesDirectory(root, space, true);
  if (!profiles)
    return {};
  auto directory = DirectoryAt(profiles.get(), profile.c_str(), true);
  if (!directory || !DirectoryAt(directory.get(), "data", true) ||
      !DirectoryAt(directory.get(), "cache", true)) {
    return {};
  }
  return root + "/spaces/" + space + "/" + kProfiles + "/" + profile;
}

bool ReclaimWebKitProfileDirectory(const std::string &root,
                                   const std::string &space,
                                   const std::string &profile) {
  if (!Valid(space, profile))
    return false;
  auto profiles = ProfilesDirectory(root, space, false);
  return profiles ? RemoveTree(profiles.get(), profile.c_str())
                  : errno == ENOENT;
}
