#ifndef RUNNER_WORKSPACE_ADMISSION_H_
#define RUNNER_WORKSPACE_ADMISSION_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// The Linux runner owns the installation until the application exits, not
// until a Flutter window, logical space, or WebView is closed.
void RegisterWorkspaceAdmission(GtkApplication* app, GtkWindow* window,
                                FlBinaryMessenger* messenger);

#ifdef LIBER_HAS_WEBKITGTK
#include <functional>
#include <string>

using WorkspaceStorageAction = std::function<void(const std::string&)>;

// Revalidate native ownership off the GTK thread before authorizing a
// profile path. Optional filesystem work runs under that check on the worker.
// The GTK callback receives an empty path unless durability is allowed.
void WithWorkspaceWebKitStorage(GtkApplication* app,
                               WorkspaceStorageAction complete,
                               WorkspaceStorageAction work = {});
#endif

#endif  // RUNNER_WORKSPACE_ADMISSION_H_
