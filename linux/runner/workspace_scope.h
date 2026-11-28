#ifndef RUNNER_WORKSPACE_SCOPE_H_
#define RUNNER_WORKSPACE_SCOPE_H_

#include <sys/types.h>

#include <memory>
#include <string>

enum class WorkspaceScopeStatus { kAdmitted, kBusy, kUnavailable };

// Native scope proof only. The caller must hold the installation directory
// lock and separately qualify the runtime and its writers for durable use.
// Use one instance per process, serialize calls, and run checks off the UI
// thread: each operation may wait for a bounded systemd transaction.
class WorkspaceScope {
 public:
  WorkspaceScope(dev_t device, ino_t inode);
  ~WorkspaceScope();

  // At most one start request, with no adoption, even after an ambiguous
  // failure. Repeat calls return the cached status, not a freshness check.
  // Closing this object never stops a unit or moves any process.
  WorkspaceScopeStatus Admit();

  // Required before any durable use. Checks the original authority and kernel
  // membership without reacquiring. Once lost, admission cannot be restored.
  bool Revalidate();

  const std::string& unit_name() const;
  const std::string& diagnostic() const;

 private:
  struct State;
  std::unique_ptr<State> state_;
};

#endif  // RUNNER_WORKSPACE_SCOPE_H_
