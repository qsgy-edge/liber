cmake_minimum_required(VERSION 3.13)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
add_executable(${BINARY_NAME}
  "main.cc"
  "my_application.cc"
  "workspace_admission.cc"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
)

# Apply the standard set of build settings. This can be removed for applications
# that need different build settings.
apply_standard_settings(${BINARY_NAME})

# Add preprocessor definitions for the application ID.
add_definitions(-DAPPLICATION_ID="${APPLICATION_ID}")

# Add dependency libraries. Add any application-specific dependencies here.
target_link_libraries(${BINARY_NAME} PRIVATE flutter)
target_link_libraries(${BINARY_NAME} PRIVATE PkgConfig::GTK)

target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")

# The existing app shell also builds without the system browser development
# package. Without this channel Dart reports SourceWebViewUnavailable on use.
pkg_check_modules(WEBKITGTK QUIET IMPORTED_TARGET webkit2gtk-4.1>=2.40)
if(WEBKITGTK_FOUND)
  target_sources(${BINARY_NAME} PRIVATE
    "book_source_webview_channel.cc"
    "webkit_profile_storage.cc"
    "workspace_scope.cc"
  )
  target_compile_definitions(${BINARY_NAME} PRIVATE LIBER_HAS_WEBKITGTK)
  target_link_libraries(${BINARY_NAME} PRIVATE PkgConfig::WEBKITGTK)

  # PCRE2 enables only the bounded URL sniffers, not DOM/JS rendering.
  pkg_check_modules(PCRE2 QUIET IMPORTED_TARGET libpcre2-8>=10.42)
  if(PCRE2_FOUND)
    target_compile_definitions(${BINARY_NAME} PRIVATE LIBER_HAS_PCRE2)
    target_link_libraries(${BINARY_NAME} PRIVATE PkgConfig::PCRE2)
  endif()
endif()
