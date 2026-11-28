#include "workspace_admission.h"

#include <fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>
#include <cstdlib>
#include <cstring>
#include <string>

#ifdef LIBER_HAS_WEBKITGTK
#include <gio/gio.h>

#include <list>
#include <memory>
#include <utility>

#include "workspace_scope.h"
#endif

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

  void Hold(GtkApplication* app, FlMethodChannel* channel, FlMethodCall* call,
            const char* address) {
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
    if (!path_.empty()) {
      close(fd);
      if (!SameDirectory(opened, identity_) || path_ != canonical) {
        fl_method_call_respond_error(call, "installationChanged",
                                     "The runner owns a different installation",
                                     nullptr, nullptr);
        return;
      }
#ifdef LIBER_HAS_WEBKITGTK
      if (scope_pending_) {
        pending_holds_.emplace_back(channel, call);
        return;
      }
#endif
      ReplyHold(call);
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
    if (!PathResolvesTo(canonical, opened)) {
      close(fd);
      fl_method_call_respond_error(call, "installationChanged",
                                   "The installation changed while opening",
                                   nullptr, nullptr);
      return;
    }
    root_fd_ = fd;
    identity_ = opened;
    path_ = canonical;
#ifdef LIBER_HAS_WEBKITGTK
    pending_holds_.emplace_back(channel, call);
    scope_pending_ = true;
    // The task owns the application (and therefore the directory lock) and
    // transfers the proof back only after Admit finishes on the worker.
    g_autoptr(GTask) task = g_task_new(app, nullptr, OnScopeFinished, this);
    g_task_set_task_data(
        task,
        new ScopeProof(
            std::make_unique<WorkspaceScope>(opened.st_dev, opened.st_ino)),
        [](gpointer data) { delete static_cast<ScopeProof*>(data); });
    g_task_run_in_thread(
        task, +[](GTask* task, gpointer, gpointer data, GCancellable*) {
          auto& proof = *static_cast<ScopeProof*>(data);
          g_task_return_int(task, static_cast<gssize>(proof->Admit()));
        });
#else
    ReplyHold(call);
#endif
  }

#ifdef LIBER_HAS_WEBKITGTK
  void RejectClosingHolds(FlMethodChannel* channel) {
    std::list<PendingHold> closing;
    for (auto it = pending_holds_.begin(); it != pending_holds_.end();) {
      auto hold = it++;
      if (hold->channel == channel) {
        closing.splice(closing.end(), pending_holds_, hold);
      }
    }
    for (const auto& hold : closing) {
      fl_method_call_respond_error(hold.call.get(), "installationUnavailable",
                                   "The workspace window closed", nullptr,
                                   nullptr);
    }
  }
#endif

 private:
  static bool PathResolvesTo(const char* path, const struct stat& identity) {
    struct stat resolved;
    return stat(path, &resolved) == 0 && SameDirectory(identity, resolved);
  }

  void ReplyHold(FlMethodCall* call) const {
#ifdef LIBER_HAS_WEBKITGTK
    if (scope_busy_) {
      fl_method_call_respond_error(call, "installationAlreadyOpen", nullptr,
                                   nullptr, nullptr);
      return;
    }
    // Admission can outlast a rename or replacement of the original path.
    g_autofree char* canonical = realpath(path_.c_str(), nullptr);
    if (!canonical || path_ != canonical ||
        !PathResolvesTo(canonical, identity_)) {
      fl_method_call_respond_error(call, "installationChanged",
                                   "The installation changed while opening",
                                   nullptr, nullptr);
      return;
    }
#endif
    g_autoptr(FlValue) value = fl_value_new_string(path_.c_str());
    fl_method_call_respond_success(call, value, nullptr);
  }

#ifdef LIBER_HAS_WEBKITGTK
  using ScopeProof = std::unique_ptr<WorkspaceScope>;

  struct PendingHold {
    PendingHold(FlMethodChannel* channel, FlMethodCall* call)
        : channel(channel),
          call(FL_METHOD_CALL(g_object_ref(call)), g_object_unref) {}

    FlMethodChannel* channel;
    std::unique_ptr<FlMethodCall, decltype(&g_object_unref)> call;
  };

  static void OnScopeFinished(GObject*, GAsyncResult* result, gpointer data) {
    auto* admission = static_cast<WorkspaceAdmission*>(data);
    auto* task = G_TASK(result);
    auto status =
        static_cast<WorkspaceScopeStatus>(g_task_propagate_int(task, nullptr));
    if (status == WorkspaceScopeStatus::kAdmitted) {
      // Keep the original receipt; this does not authorize a profile or a
      // writer. Durable use will need Revalidate and runtime qualification.
      admission->scope_ =
          std::move(*static_cast<ScopeProof*>(g_task_get_task_data(task)));
    } else if (status == WorkspaceScopeStatus::kBusy) {
      admission->scope_busy_ = true;
      close(admission->root_fd_);
      admission->root_fd_ = -1;
    }
    admission->scope_pending_ = false;
    while (!admission->pending_holds_.empty()) {
      auto call = std::move(admission->pending_holds_.front().call);
      admission->pending_holds_.pop_front();
      admission->ReplyHold(call.get());
    }
  }

  bool scope_pending_ = false;
  bool scope_busy_ = false;
  ScopeProof scope_;
  std::list<PendingHold> pending_holds_;
#endif
  int root_fd_ = -1;
  struct stat identity_ = {};
  std::string path_;
};

struct WorkspaceAdmissionChannel {
  GtkApplication* app;
  WorkspaceAdmission* admission;
  // Kept alive by channel.
  FlBinaryMessenger* messenger;
  FlMethodChannel* channel;
};

void DisconnectChannel(GtkWidget*, gpointer data) {
  auto* registration = static_cast<WorkspaceAdmissionChannel*>(data);
  // A null method handler leaves the binary callback installed. Removing the
  // binary handler lets Flutter answer later messages as unhandled.
  fl_binary_messenger_set_message_handler_on_channel(
      registration->messenger, kChannel, nullptr, nullptr, nullptr);
#ifdef LIBER_HAS_WEBKITGTK
  registration->admission->RejectClosingHolds(registration->channel);
#endif
}

void HandleCall(FlMethodChannel* channel, FlMethodCall* call, gpointer data) {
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
  auto* registration = static_cast<WorkspaceAdmissionChannel*>(data);
  registration->admission->Hold(registration->app, channel, call,
                                fl_value_get_string(args));
}

}  // namespace

void RegisterWorkspaceAdmission(GtkApplication* app, GtkWindow* window,
                                FlBinaryMessenger* messenger) {
  auto* object = G_OBJECT(app);
  auto* admission = static_cast<WorkspaceAdmission*>(
      g_object_get_data(object, kWorkspaceAdmission));
  if (!admission) {
    admission = new WorkspaceAdmission();
    g_object_set_data_full(
        object, kWorkspaceAdmission, admission,
        [](gpointer data) { delete static_cast<WorkspaceAdmission*>(data); });
  }
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  auto* channel =
      fl_method_channel_new(messenger, kChannel, FL_METHOD_CODEC(codec));
  auto* registration =
      new WorkspaceAdmissionChannel{app, admission, messenger, channel};
  fl_method_channel_set_method_call_handler(channel, HandleCall, registration,
                                            nullptr);
  g_signal_connect_data(
      window, "destroy", G_CALLBACK(DisconnectChannel), registration,
      [](gpointer data, GClosure*) {
        auto* registration = static_cast<WorkspaceAdmissionChannel*>(data);
        g_object_unref(registration->channel);
        delete registration;
      },
      static_cast<GConnectFlags>(0));
}
