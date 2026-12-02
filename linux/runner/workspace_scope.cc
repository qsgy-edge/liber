#include "workspace_scope.h"

#include <fcntl.h>
#include <gio/gio.h>
#include <linux/magic.h>
#include <sys/stat.h>
#include <sys/vfs.h>
#include <unistd.h>

#include <cstdint>
#include <sstream>
#include <utility>

namespace {

constexpr char kBusName[] = "org.freedesktop.DBus";
constexpr char kBusPath[] = "/org/freedesktop/DBus";
constexpr char kSystemd[] = "org.freedesktop.systemd1";
constexpr char kManagerPath[] = "/org/freedesktop/systemd1";
constexpr char kManager[] = "org.freedesktop.systemd1.Manager";
constexpr char kUnit[] = "org.freedesktop.systemd1.Unit";
constexpr char kScope[] = "org.freedesktop.systemd1.Scope";
constexpr char kProperties[] = "org.freedesktop.DBus.Properties";
constexpr char kCgroupMount[] = "/sys/fs/cgroup";
constexpr gint64 kBudget = 3 * G_TIME_SPAN_SECOND;

class Fd {
 public:
  explicit Fd(int value) : value_(value) {}
  ~Fd() {
    if (value_ >= 0) close(value_);
  }
  Fd(const Fd&) = delete;
  Fd& operator=(const Fd&) = delete;
  int get() const { return value_; }
  void Swap(Fd& other) { std::swap(value_, other.value_); }
  int Release() { return std::exchange(value_, -1); }

 private:
  int value_;
};

class ThreadContext {
 public:
  explicit ThreadContext(GMainContext* context) : context_(context) {
    g_main_context_push_thread_default(context_);
  }
  ~ThreadContext() { g_main_context_pop_thread_default(context_); }

 private:
  GMainContext* context_;
};

std::string UnitName(dev_t device, ino_t inode) {
  const std::string key =
      "liber-webkit:" + std::to_string(static_cast<uintmax_t>(device)) + ":" +
      std::to_string(static_cast<uintmax_t>(inode));
  g_autofree char* hash =
      g_compute_checksum_for_string(G_CHECKSUM_SHA256, key.c_str(), key.size());
  return std::string("liber-webkit-") + hash + ".scope";
}

std::string ReadProc(const std::string& path, size_t limit) {
  Fd fd(open(path.c_str(), O_RDONLY | O_CLOEXEC));
  if (fd.get() < 0) return {};
  std::string text;
  char buffer[4096];
  while (text.size() < limit) {
    const auto count = read(fd.get(), buffer, sizeof(buffer));
    if (count < 0) return {};
    if (count == 0) return text;
    text.append(buffer, count);
  }
  return {};
}

std::string UnifiedGroup(const std::string& proc) {
  std::string text = ReadProc(proc + "/cgroup", 4096);
  if (text.compare(0, 4, "0::/") != 0 || text.find('\n') != text.size() - 1) {
    return {};
  }
  return text.substr(3, text.size() - 4);
}

bool HasUnitBasename(const std::string& group, const std::string& name) {
  const auto slash = group.rfind('/');
  return slash != std::string::npos &&
         group.compare(slash + 1, std::string::npos, name) == 0;
}

std::string UnifiedRootMountId() {
  std::istringstream mounts(ReadProc("/proc/self/mountinfo", 64 * 1024));
  std::string mount_id;
  for (std::string line; std::getline(mounts, line);) {
    std::istringstream fields(line);
    std::string id, parent, device, root, target;
    if (!(fields >> id >> parent >> device >> root >> target) ||
        target != kCgroupMount) {
      continue;
    }
    if (!mount_id.empty() || root != "/" ||
        line.find(" - cgroup2 ") == std::string::npos) {
      return {};
    }
    mount_id = id;
  }
  return mount_id;
}

std::string MountId(int fd) {
  const auto text = ReadProc("/proc/self/fdinfo/" + std::to_string(fd), 4096);
  const auto start = text.find("\nmnt_id:\t");
  if (start == std::string::npos) return {};
  const auto value = start + sizeof("\nmnt_id:\t") - 1;
  return text.substr(value, text.find('\n', value) - value);
}

// An open cgroup fd pins the inode identity, not the scope's population.
int OpenKernelScope(const std::string& group, gint64 deadline) {
  const auto mount_id = UnifiedRootMountId();
  if (mount_id.empty() || UnifiedGroup("/proc/self") != group) return -1;
  constexpr int flags = O_PATH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC;
  Fd directory(open(kCgroupMount, flags));
  struct statfs root_fs;
  if (directory.get() < 0 || MountId(directory.get()) != mount_id ||
      fstatfs(directory.get(), &root_fs) != 0 ||
      root_fs.f_type != CGROUP2_SUPER_MAGIC) {
    return -1;
  }
  // Resolve a single component at a time so O_NOFOLLOW covers every step.
  // Do not descend through a mount, even a bind on the same filesystem.
  for (size_t start = 1;;) {
    if (g_get_monotonic_time() >= deadline) return -1;
    const auto end = group.find('/', start);
    const auto component = group.substr(start, end - start);
    if (component.empty() || component == "." || component == "..") return -1;
    Fd child(openat(directory.get(), component.c_str(), flags));
    if (child.get() < 0 || MountId(child.get()) != mount_id) return -1;
    directory.Swap(child);
    if (end == std::string::npos) break;
    start = end + 1;
  }
  if (UnifiedGroup("/proc/self") != group) return -1;
  return directory.Release();
}

bool SameInode(int lhs, int rhs) {
  struct stat a, b;
  return fstat(lhs, &a) == 0 && fstat(rhs, &b) == 0 && a.st_dev == b.st_dev &&
         a.st_ino == b.st_ino;
}

GDBusConnection* ConnectUserBus(const std::string& address,
                                GMainContext* context, gint64 deadline) {
  struct Pending {
    GDBusConnection* bus = nullptr;
    bool finished = false;
  } pending;
  g_autoptr(GCancellable) cancel = g_cancellable_new();
  g_autoptr(GSource) timer = g_timeout_source_new(0);
  g_source_set_ready_time(timer, deadline);
  g_source_set_callback(
      timer,
      +[](gpointer data) -> gboolean {
        g_cancellable_cancel(G_CANCELLABLE(data));
        return G_SOURCE_REMOVE;
      },
      cancel, nullptr);
  g_source_attach(timer, context);
  g_autoptr(GDBusAuthObserver) auth = g_dbus_auth_observer_new();
  g_signal_connect(auth, "allow-mechanism",
                   G_CALLBACK(+[](GDBusAuthObserver*, const char* mechanism,
                                  gpointer) -> gboolean {
                     return g_str_equal(mechanism, "EXTERNAL");
                   }),
                   nullptr);
  g_dbus_connection_new_for_address(
      address.c_str(),
      static_cast<GDBusConnectionFlags>(
          G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
          G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION),
      auth, cancel,
      +[](GObject*, GAsyncResult* result, gpointer data) {
        auto* pending = static_cast<Pending*>(data);
        pending->bus =
            g_dbus_connection_new_for_address_finish(result, nullptr);
        pending->finished = true;
      },
      &pending);
  while (!pending.finished) g_main_context_iteration(context, TRUE);
  g_source_destroy(timer);
  return pending.bus;
}

GVariant* Call(GDBusConnection* bus, const char* destination, const char* path,
               const char* interface, const char* method, GVariant* args,
               const GVariantType* reply_type, gint64 deadline,
               GError** error = nullptr) {
  g_autoptr(GVariant) parameters = args ? g_variant_ref_sink(args) : nullptr;
  const auto remaining = deadline - g_get_monotonic_time();
  if (remaining <= 0) return nullptr;
  return g_dbus_connection_call_sync(bus, destination, path, interface, method,
                                     parameters, reply_type,
                                     G_DBUS_CALL_FLAGS_NO_AUTO_START,
                                     (remaining + 999) / 1000, nullptr, error);
}

bool RemoteErrorIs(const GError* error, const char* name) {
  if (!error || !g_dbus_error_is_remote_error(error)) return false;
  g_autofree char* remote = g_dbus_error_get_remote_error(error);
  return g_strcmp0(remote, name) == 0;
}

bool PrivateManagerMatches(const std::string& path, uid_t uid, guint32 pid,
                           gint64 deadline) {
  if (g_get_monotonic_time() >= deadline) return false;
  // This kernel peer is independent of the bus's claim about its name owner.
  g_autoptr(GSocket) socket =
      g_socket_new(G_SOCKET_FAMILY_UNIX, G_SOCKET_TYPE_STREAM,
                   G_SOCKET_PROTOCOL_DEFAULT, nullptr);
  if (!socket) return false;
  g_socket_set_blocking(socket, FALSE);
  g_autoptr(GSocketAddress) address = g_unix_socket_address_new(path.c_str());
  g_autoptr(GError) error = nullptr;
  if (!g_socket_connect(socket, address, nullptr, &error)) {
    const auto remaining = deadline - g_get_monotonic_time();
    if (!g_error_matches(error, G_IO_ERROR, G_IO_ERROR_PENDING) ||
        remaining <= 0 ||
        !g_socket_condition_timed_wait(socket, G_IO_OUT, remaining, nullptr,
                                       nullptr) ||
        !g_socket_check_connect_result(socket, nullptr)) {
      return false;
    }
  }
  g_autoptr(GCredentials) peer = g_socket_get_credentials(socket, nullptr);
  return peer && g_credentials_get_unix_user(peer, nullptr) == uid &&
         g_credentials_get_unix_pid(peer, nullptr) == static_cast<pid_t>(pid);
}

GVariant* StartArgs(const std::string& name, guint32 pid) {
  GVariantBuilder props;
  g_variant_builder_init(&props, G_VARIANT_TYPE("a(sv)"));
  g_variant_builder_add(
      &props, "(sv)", "Description",
      g_variant_new_string("Liber installation WebKit scope"));
  g_variant_builder_add(
      &props, "(sv)", "PIDs",
      g_variant_new_fixed_array(G_VARIANT_TYPE_UINT32, &pid, 1, sizeof(pid)));
  g_variant_builder_add(&props, "(sv)", "Delegate",
                        g_variant_new_boolean(FALSE));
  return g_variant_new(
      "(ss@a(sv)@a(sa(sv)))", name.c_str(), "fail",
      g_variant_builder_end(&props),
      g_variant_new_array(G_VARIANT_TYPE("(sa(sv))"), nullptr, 0));
}

class JobWatch {
 public:
  JobWatch(GDBusConnection* bus, const std::string& owner,
           const std::string& unit)
      : bus_(bus),
        owner_(owner),
        unit_(unit),
        match_("type='signal',sender='" + owner + "',path='" + kManagerPath +
               "',interface='" + kManager + "',member='JobRemoved',arg2='" +
               unit + "'") {}

  bool Subscribe(gint64 deadline) {
    subscription_ = g_dbus_connection_signal_subscribe(
        bus_, owner_.c_str(), kManager, "JobRemoved", kManagerPath, nullptr,
        G_DBUS_SIGNAL_FLAGS_NO_MATCH_RULE, OnRemoved, this, nullptr);
    g_autoptr(GVariant) match = Call(
        bus_, kBusName, kBusPath, kBusName, "AddMatch",
        g_variant_new("(s)", match_.c_str()), G_VARIANT_TYPE_UNIT, deadline);
    if (!match) return false;
    matched_ = true;
    g_autoptr(GVariant) subscribed =
        Call(bus_, owner_.c_str(), kManagerPath, kManager, "Subscribe", nullptr,
             G_VARIANT_TYPE_UNIT, deadline);
    subscribed_ = subscribed != nullptr;
    return subscribed_;
  }

  bool Wait(GMainContext* context, const char* path, gint64 deadline) {
    // Signals that raced the synchronous start reply are already queued on
    // this private context, which is not dispatched until the job is known.
    job_ = path;
    g_autoptr(GSource) timer = g_timeout_source_new(0);
    g_source_set_ready_time(timer, deadline);
    g_source_set_callback(
        timer, +[](gpointer) -> gboolean { return G_SOURCE_REMOVE; }, nullptr,
        nullptr);
    g_source_attach(timer, context);
    while (result_.empty() && g_get_monotonic_time() < deadline) {
      g_main_context_iteration(context, TRUE);
    }
    g_source_destroy(timer);
    return result_ == "done" && g_get_monotonic_time() < deadline;
  }

  ~JobWatch() {
    if (subscription_)
      g_dbus_connection_signal_unsubscribe(bus_, subscription_);
    if (subscribed_)
      Send(owner_.c_str(), kManagerPath, kManager, "Unsubscribe", nullptr);
    if (matched_)
      Send(kBusName, kBusPath, kBusName, "RemoveMatch",
           g_variant_new("(s)", match_.c_str()));
  }

 private:
  static void OnRemoved(GDBusConnection*, const char*, const char*, const char*,
                        const char*, GVariant* args, gpointer data) {
    auto* watch = static_cast<JobWatch*>(data);
    if (!g_variant_is_of_type(args, G_VARIANT_TYPE("(uoss)"))) return;
    guint32 id;
    const char *path, *unit, *result;
    g_variant_get(args, "(u&o&s&s)", &id, &path, &unit, &result);
    if (id && watch->job_ == path && watch->unit_ == unit &&
        watch->job_ ==
            std::string(kManagerPath) + "/job/" + std::to_string(id)) {
      watch->result_ = result;
    }
  }

  void Send(const char* to, const char* path, const char* interface,
            const char* method, GVariant* args) {
    g_dbus_connection_call(bus_, to, path, interface, method, args, nullptr,
                           G_DBUS_CALL_FLAGS_NO_AUTO_START, 1000, nullptr,
                           nullptr, nullptr);
  }

  GDBusConnection* bus_;
  const std::string& owner_;
  const std::string& unit_;
  const std::string match_;
  guint subscription_ = 0;
  bool matched_ = false;
  bool subscribed_ = false;
  std::string job_;
  std::string result_;
};

bool IsStringProperty(GVariant* props, const char* key, const char* expected) {
  const char* value;
  return g_variant_lookup(props, key, "&s", &value) &&
         g_str_equal(value, expected);
}

}  // namespace

struct WorkspaceScope::State {
  explicit State(std::string unit_name) : unit_name(std::move(unit_name)) {}
  ~State() { DropProof(); }

  void DropProof() {
    g_clear_object(&bus);
    if (kernel_scope >= 0) close(std::exchange(kernel_scope, -1));
  }

  GVariant* Manager(const char* method, GVariant* args,
                    const GVariantType* reply_type, gint64 deadline,
                    GError** error = nullptr) const {
    return Call(bus, owner.c_str(), kManagerPath, kManager, method, args,
                reply_type, deadline, error);
  }

  std::string CurrentOwner(gint64 deadline) const {
    g_autoptr(GVariant) reply =
        Call(bus, kBusName, kBusPath, kBusName, "GetNameOwner",
             g_variant_new("(s)", kSystemd), G_VARIANT_TYPE("(s)"), deadline);
    if (!reply) return {};
    const char* name;
    g_variant_get(reply, "(&s)", &name);
    return g_dbus_is_unique_name(name) ? name : "";
  }

  bool VerifyManager(gint64 deadline) {
    if (static_cast<guint32>(getpid()) != pid || geteuid() != uid ||
        owner.empty() || CurrentOwner(deadline) != owner) {
      return false;
    }
    g_autoptr(GVariant) reply =
        Call(bus, kBusName, kBusPath, kBusName, "GetConnectionCredentials",
             g_variant_new("(s)", owner.c_str()), G_VARIANT_TYPE("(a{sv})"),
             deadline);
    if (!reply) return false;
    g_autoptr(GVariant) credentials = g_variant_get_child_value(reply, 0);
    guint32 manager_uid, peer_pid;
    if (!g_variant_lookup(credentials, "UnixUserID", "u", &manager_uid) ||
        !g_variant_lookup(credentials, "ProcessID", "u", &peer_pid) ||
        manager_uid != uid || peer_pid <= 1 || peer_pid == pid ||
        (manager_pid != 0 && manager_pid != peer_pid) ||
        !PrivateManagerMatches(runtime_dir + "/systemd/private", uid, peer_pid,
                               deadline) ||
        UnifiedGroup("/proc/" + std::to_string(peer_pid)) !=
            manager_group + "/init.scope") {
      return false;
    }
    manager_pid = peer_pid;
    return true;
  }

  GVariant* UnitProperties(const char* path, const char* interface,
                           gint64 deadline) const {
    g_autoptr(GVariant) reply = Call(bus, owner.c_str(), path, kProperties,
                                     "GetAll", g_variant_new("(s)", interface),
                                     G_VARIANT_TYPE("(a{sv})"), deadline);
    return reply ? g_variant_get_child_value(reply, 0) : nullptr;
  }

  bool VerifyScope(gint64 deadline) {
    g_autoptr(GVariant) named =
        Manager("GetUnit", g_variant_new("(s)", unit_name.c_str()),
                G_VARIANT_TYPE("(o)"), deadline);
    g_autoptr(GVariant) by_pid =
        Manager("GetUnitByPID", g_variant_new("(u)", pid),
                G_VARIANT_TYPE("(o)"), deadline);
    if (!named || !by_pid || !g_variant_equal(named, by_pid)) return false;
    const char* path;
    g_variant_get(named, "(&o)", &path);
    g_autoptr(GVariant) unit = UnitProperties(path, kUnit, deadline);
    gboolean transient;
    if (!unit || !IsStringProperty(unit, "Id", unit_name.c_str()) ||
        !IsStringProperty(unit, "LoadState", "loaded") ||
        !IsStringProperty(unit, "ActiveState", "active") ||
        !g_variant_lookup(unit, "Transient", "b", &transient) || !transient) {
      return false;
    }
    g_autoptr(GVariant) scope = UnitProperties(path, kScope, deadline);
    gboolean delegated;
    const char* control_group;
    if (!scope || !g_variant_lookup(scope, "Delegate", "b", &delegated) ||
        delegated ||
        !g_variant_lookup(scope, "ControlGroup", "&s", &control_group)) {
      return false;
    }
    const std::string group = control_group;
    if (group.compare(0, manager_group.size() + 1, manager_group + "/") != 0 ||
        !HasUnitBasename(group, unit_name) || CurrentOwner(deadline) != owner) {
      return false;
    }
    Fd verified(OpenKernelScope(group, deadline));
    if (verified.get() < 0 || g_get_monotonic_time() >= deadline) return false;
    if (kernel_scope >= 0) {
      return group == kernel_group && SameInode(kernel_scope, verified.get());
    }
    kernel_group = group;
    kernel_scope = verified.Release();
    return true;
  }

  WorkspaceScopeStatus TryAdmit(gint64 deadline) {
    pid = getpid();
    uid = geteuid();
    const std::string user = std::to_string(uid);
    runtime_dir = "/run/user/" + user;
    manager_group =
        "/user.slice/user-" + user + ".slice/user@" + user + ".service";
    g_autoptr(GMainContext) context = g_main_context_new();
    ThreadContext thread_context(context);
    diagnostic = "Local systemd user bus unavailable";
    bus =
        ConnectUserBus("unix:path=" + runtime_dir + "/bus", context, deadline);
    if (!bus || g_get_monotonic_time() >= deadline)
      return WorkspaceScopeStatus::kUnavailable;
    owner = CurrentOwner(deadline);
    diagnostic = "Local systemd user manager unverified";
    if (!VerifyManager(deadline)) return WorkspaceScopeStatus::kUnavailable;

    g_autoptr(GError) error = nullptr;
    g_autoptr(GVariant) existing =
        Manager("GetUnit", g_variant_new("(s)", unit_name.c_str()),
                G_VARIANT_TYPE("(o)"), deadline, &error);
    if (existing) {
      diagnostic = "Installation scope already exists";
      return WorkspaceScopeStatus::kBusy;
    }
    diagnostic = "Could not establish whether the installation scope exists";
    if (!RemoteErrorIs(error, "org.freedesktop.systemd1.NoSuchUnit")) {
      return WorkspaceScopeStatus::kUnavailable;
    }
    const std::string before = UnifiedGroup("/proc/self");
    diagnostic =
        "Unsupported unified cgroup view or inherited installation scope";
    if (before.empty() || HasUnitBasename(before, unit_name) ||
        UnifiedRootMountId().empty()) {
      return WorkspaceScopeStatus::kUnavailable;
    }

    {
      JobWatch job(bus, owner, unit_name);
      diagnostic = "Could not watch the scope start job";
      if (!job.Subscribe(deadline)) return WorkspaceScopeStatus::kUnavailable;
      g_clear_error(&error);
      g_autoptr(GVariant) start =
          Manager("StartTransientUnit", StartArgs(unit_name, pid),
                  G_VARIANT_TYPE("(o)"), deadline, &error);
      if (!start) {
        if (RemoteErrorIs(error, "org.freedesktop.systemd1.UnitExists")) {
          diagnostic = "Installation scope already exists";
          return WorkspaceScopeStatus::kBusy;
        }
        // A failed call can have moved us already. Looking for the name now
        // would not distinguish a competing scope from our own late start.
        diagnostic = "Scope start was refused or its result is unknown";
        return WorkspaceScopeStatus::kUnavailable;
      }
      const char* path;
      g_variant_get(start, "(&o)", &path);
      diagnostic = "Scope start job failed or its completion was not confirmed";
      if (!job.Wait(context, path, deadline))
        return WorkspaceScopeStatus::kUnavailable;
    }
    diagnostic =
        "Scope job completed but manager or kernel membership is unverified";
    if (!VerifyManager(deadline) || !VerifyScope(deadline)) {
      return WorkspaceScopeStatus::kUnavailable;
    }
    diagnostic.clear();
    return WorkspaceScopeStatus::kAdmitted;
  }

  const std::string unit_name;
  std::string diagnostic;
  GDBusConnection* bus = nullptr;
  std::string owner;
  std::string runtime_dir;
  std::string manager_group;
  std::string kernel_group;
  guint32 pid = 0;
  guint32 manager_pid = 0;
  uid_t uid = 0;
  int kernel_scope = -1;
  bool attempted = false;
  WorkspaceScopeStatus status = WorkspaceScopeStatus::kUnavailable;
};

WorkspaceScope::WorkspaceScope(dev_t device, ino_t inode)
    : state_(std::make_unique<State>(UnitName(device, inode))) {}

WorkspaceScope::~WorkspaceScope() = default;

WorkspaceScopeStatus WorkspaceScope::Admit() {
  if (!state_->attempted) {
    state_->attempted = true;
    state_->status = state_->TryAdmit(g_get_monotonic_time() + kBudget);
    if (state_->status != WorkspaceScopeStatus::kAdmitted) state_->DropProof();
  }
  return state_->status;
}

bool WorkspaceScope::Revalidate() {
  if (state_->status != WorkspaceScopeStatus::kAdmitted) return false;
  const auto deadline = g_get_monotonic_time() + kBudget;
  if (state_->VerifyManager(deadline) && state_->VerifyScope(deadline))
    return true;
  state_->diagnostic = "Original scope authority or kernel membership was lost";
  state_->status = WorkspaceScopeStatus::kUnavailable;
  state_->DropProof();
  return false;
}

const std::string& WorkspaceScope::unit_name() const {
  return state_->unit_name;
}

const std::string& WorkspaceScope::diagnostic() const {
  return state_->diagnostic;
}
