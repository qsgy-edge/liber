#ifndef RUNNER_WORKSPACE_ADMISSION_H_
#define RUNNER_WORKSPACE_ADMISSION_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// The Linux runner owns the installation until the application exits, not
// until a Flutter window, logical space, or WebView is closed.
void RegisterWorkspaceAdmission(GtkApplication* app, GtkWindow* window,
                                FlBinaryMessenger* messenger);

#endif  // RUNNER_WORKSPACE_ADMISSION_H_
