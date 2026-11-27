#include "workspace_admission.h"

#include <fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>
#include <cstdlib>
#include <cstring>
#include <string>

namespace {

constexpr char kChannel[] = "liber/linux_workspace";
constexpr char kWorkspaceAdmission[] = "liber-workspace-admission";

bool SameDirectory(const struct stat& first, const struct stat& second) {
  return first.st_dev == second.st_dev && first.st_ino == second.st_ino;
}

void ReplyFilesystemError(FlMethodCall* call, int error) {
  fl_method_call_respond_error(call, "installationUnavailable",
                               g_strerror(error), nullptr, nullptr);
}

class WorkspaceAdmission {
 public:
  ~WorkspaceAdmission() {
    if (root_fd_ != -1) close(root_fd_);
  }

  void Hold(FlMethodCall* call, const char* address) {
    g_autofree char* canonical = realpath(address, nullptr);
    if (!canonical) {
      ReplyFilesystemError(call, errno);
      return;
    }
    int fd = open(canonical, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW);
    if (fd == -1) {
      ReplyFilesystemError(call, errno);
      return;
    }
    struct stat opened;
    if (fstat(fd, &opened) == -1) {
      const auto error = errno;
      close(fd);
      ReplyFilesystemError(call, error);
      return;
    }
    if (root_fd_ != -1) {
      close(fd);
      if (!SameDirectory(opened, identity_) || path_ != canonical) {
        fl_method_call_respond_error(call, "installationChanged",
                                     "The runner owns a different installation",
                                     nullptr, nullptr);
        return;
      }
      ReplyPath(call);
      return;
    }
    // Lock the directory inode, not a pathname or replaceable lock file. No
    // persistent WebKit ownership can be inferred from this app-only lock.
    int locked;
    do {
      locked = flock(fd, LOCK_EX | LOCK_NB);
    } while (locked == -1 && errno == EINTR);
    if (locked == -1) {
      const auto error = errno;
      close(fd);
      if (error == EWOULDBLOCK || error == EAGAIN) {
        fl_method_call_respond_error(call, "installationAlreadyOpen", nullptr,
                                     nullptr, nullptr);
      } else {
        ReplyFilesystemError(call, error);
      }
      return;
    }
    struct stat resolved;
    if (stat(canonical, &resolved) == -1 || !SameDirectory(opened, resolved)) {
      close(fd);
      fl_method_call_respond_error(call, "installationChanged",
                                   "The installation changed while opening",
                                   nullptr, nullptr);
      return;
    }
    root_fd_ = fd;
    identity_ = opened;
    path_ = canonical;
    ReplyPath(call);
  }

 private:
  void ReplyPath(FlMethodCall* call) const {
    g_autoptr(FlValue) value = fl_value_new_string(path_.c_str());
    fl_method_call_respond_success(call, value, nullptr);
  }

  int root_fd_ = -1;
  struct stat identity_ = {};
  std::string path_;
};

void HandleCall(FlMethodChannel*, FlMethodCall* call, gpointer data) {
  if (strcmp(fl_method_call_get_name(call), "hold") != 0) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  FlValue* args = fl_method_call_get_args(call);
  if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_STRING ||
      !g_path_is_absolute(fl_value_get_string(args))) {
    fl_method_call_respond_error(call, "invalidInstallation",
                                 "An absolute installation path is required",
                                 nullptr, nullptr);
    return;
  }
  static_cast<WorkspaceAdmission*>(data)->Hold(call, fl_value_get_string(args));
}

}  // namespace

void RegisterWorkspaceAdmission(GtkApplication* app, GtkWindow* window,
                                FlBinaryMessenger* messenger) {
  auto* object = G_OBJECT(app);
  auto* admission = static_cast<WorkspaceAdmission*>(
      g_object_get_data(object, kWorkspaceAdmission));
  if (!admission) {
    admission = new WorkspaceAdmission();
    g_object_set_data_full(object, kWorkspaceAdmission, admission,
                           [](gpointer data) {
                             delete static_cast<WorkspaceAdmission*>(data);
                           });
  }
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  auto* channel =
      fl_method_channel_new(messenger, kChannel, FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel, HandleCall, admission,
                                            nullptr);
  g_signal_connect_data(
      window, "destroy",
      G_CALLBACK(+[](GtkWidget*, gpointer data) {
        fl_method_channel_set_method_call_handler(FL_METHOD_CHANNEL(data),
                                                 nullptr, nullptr, nullptr);
      }),
      channel, [](gpointer data, GClosure*) { g_object_unref(data); },
      static_cast<GConnectFlags>(0));
}
