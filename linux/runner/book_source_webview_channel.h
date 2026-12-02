#ifndef LIBER_BOOK_SOURCE_WEBVIEW_CHANNEL_H_
#define LIBER_BOOK_SOURCE_WEBVIEW_CHANNEL_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

void RegisterBookSourceWebViewChannel(GtkApplication* app, GtkWindow* window,
                                      FlBinaryMessenger* messenger);

#endif  // LIBER_BOOK_SOURCE_WEBVIEW_CHANNEL_H_
