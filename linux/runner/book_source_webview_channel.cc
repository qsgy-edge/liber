#include "book_source_webview_channel.h"

#include "webkit_profile_storage.h"
#include "workspace_admission.h"

#include <libsoup/soup.h>
#include <webkit2/webkit2.h>

#ifdef LIBER_HAS_PCRE2
#define PCRE2_CODE_UNIT_WIDTH 8
#include <pcre2.h>
#endif

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <map>
#include <memory>
#include <set>
#include <string>
#include <utility>
#include <vector>

namespace {

constexpr char kChannel[] = "liber/linux_book_source_webview";
constexpr char kHatchChannel[] = "liber/linux_source_hatch";
constexpr char kWebViewProfiles[] = "liber-webview-profiles";
constexpr guint kTimeoutMs = 60000;
constexpr guint kEvalIntervalMs = 1000;
constexpr int kEvalRetries = 31;
constexpr size_t kMaxTlsRetries = 8;
constexpr size_t kMaxTextBytes = 8 * 1024 * 1024;
constexpr size_t kMaxOptionBytes = 64 * 1024;
constexpr size_t kMaxSnifferPatternBytes = 4 * 1024;
constexpr size_t kMaxSnifferUrlBytes = 8 * 1024;

enum class SnifferMode { kNone, kSource, kOverride };

struct SnifferError {
  const char* code;
  const char* message;
};

#ifdef LIBER_HAS_PCRE2
class WholeUrlMatcher {
 public:
  enum class Outcome { kNoMatch, kMatch, kLimit, kError };

  SnifferError Compile(const std::string& pattern) {
    constexpr SnifferError setup_error{
        "snifferMatcherFailure", "Linux WebView could not set up PCRE2"};
    std::unique_ptr<pcre2_compile_context,
                    decltype(&pcre2_compile_context_free)>
        context(pcre2_compile_context_create(nullptr),
                pcre2_compile_context_free);
    if (!context ||
        pcre2_set_parens_nest_limit(context.get(), kNestingLimit) != 0) {
      return setup_error;
    }
    int error = 0;
    PCRE2_SIZE offset = 0;
    constexpr uint32_t options =
        PCRE2_UTF | PCRE2_NEVER_BACKSLASH_C | PCRE2_ANCHORED | PCRE2_ENDANCHORED;
    code_.reset(pcre2_compile(reinterpret_cast<PCRE2_SPTR>(pattern.data()),
                              pattern.size(), options, &error, &offset,
                              context.get()));
    if (!code_) {
      if (error == PCRE2_ERROR_HEAP_FAILED) return setup_error;
      return {"invalidSnifferRegex",
              "Linux WebView sniffer requires valid bounded PCRE2 syntax"};
    }
    match_context_.reset(pcre2_match_context_create(nullptr));
    // Only the full-match span is needed, not the captures.
    match_data_.reset(pcre2_match_data_create(1, nullptr));
    if (!match_context_ || !match_data_ ||
        pcre2_set_match_limit(match_context_.get(), kMatchLimit) != 0 ||
        pcre2_set_depth_limit(match_context_.get(), kDepthLimit) != 0 ||
        pcre2_set_heap_limit(match_context_.get(), kHeapLimitKiB) != 0) {
      return setup_error;
    }
    return {};
  }

  Outcome Match(const char* url, size_t length) {
    if (attempts_ == kMaxAttempts) return Outcome::kLimit;
    ++attempts_;
    const int rc =
        pcre2_match(code_.get(), reinterpret_cast<PCRE2_SPTR>(url), length, 0,
                    PCRE2_NO_JIT, match_data_.get(), match_context_.get());
    if (rc >= 0) {
      // PCRE2 constructs like \K and (*ACCEPT) can change the reported span.
      const auto* span = pcre2_get_ovector_pointer(match_data_.get());
      if (span[0] == 0 && span[1] == length) return Outcome::kMatch;
      return Outcome::kNoMatch;
    }
    if (rc == PCRE2_ERROR_NOMATCH) return Outcome::kNoMatch;
    if (rc == PCRE2_ERROR_MATCHLIMIT || rc == PCRE2_ERROR_DEPTHLIMIT ||
        rc == PCRE2_ERROR_HEAPLIMIT) {
      return Outcome::kLimit;
    }
    return Outcome::kError;
  }

 private:
  static constexpr uint32_t kNestingLimit = 32;
  static constexpr unsigned kMaxAttempts = 256;
  static constexpr uint32_t kMatchLimit = 10000;
  static constexpr uint32_t kDepthLimit = 128;
  static constexpr uint32_t kHeapLimitKiB = 256;

  std::unique_ptr<pcre2_code, decltype(&pcre2_code_free)> code_{
      nullptr, pcre2_code_free};
  std::unique_ptr<pcre2_match_context, decltype(&pcre2_match_context_free)>
      match_context_{nullptr, pcre2_match_context_free};
  std::unique_ptr<pcre2_match_data, decltype(&pcre2_match_data_free)>
      match_data_{nullptr, pcre2_match_data_free};
  unsigned attempts_ = 0;
};
#endif

bool IsWebUrl(const char* url) {
  if (!url || strnlen(url, kMaxOptionBytes + 1) > kMaxOptionBytes) return false;
  g_autoptr(GUri) uri = g_uri_parse(url, G_URI_FLAGS_NONE, nullptr);
  if (!uri) return false;
  const char* scheme = g_uri_get_scheme(uri);
  const char* host = g_uri_get_host(uri);
  // ADR 0011 accepts LAN and loopback as well as public addresses.
  return host && *host &&
         (g_strcmp0(scheme, "http") == 0 || g_strcmp0(scheme, "https") == 0);
}

size_t SnifferCandidateLength(const char* url) {
  if (!url) return 0;
  const size_t length = strnlen(url, kMaxSnifferUrlBytes + 1);
  if (length <= kMaxSnifferUrlBytes) return IsWebUrl(url) ? length : 0;

  // An over-limit WebKit request URL can only fail, not reach the matcher.
  // Check for an HTTP(S) scheme and nonempty authority without a full parse.
  const char* authority = nullptr;
  if (g_ascii_strncasecmp(url, "http://", 7) == 0) {
    authority = url + 7;
  } else if (g_ascii_strncasecmp(url, "https://", 8) == 0) {
    authority = url + 8;
  }
  return authority && !strchr("/?#", *authority) ? length : 0;
}

bool IsHeaderValue(const char* text) {
  for (const unsigned char* p = reinterpret_cast<const unsigned char*>(text);
       *p; ++p) {
    if ((*p < 0x20 && *p != '\t') || *p == 0x7f) return false;
  }
  return true;
}

bool IsHeaderName(const char* name) {
  if (!*name) return false;
  for (const unsigned char* p = reinterpret_cast<const unsigned char*>(name);
       *p; ++p) {
    if (!g_ascii_isalnum(*p) && !strchr("!#$%&'*+-.^_`|~", *p)) return false;
  }
  return true;
}

const char* Text(FlValue* value) {
  return value && fl_value_get_type(value) == FL_VALUE_TYPE_STRING
             ? fl_value_get_string(value)
             : nullptr;
}

struct PartitionMessageCodec {
  FlStandardMessageCodec parent_instance;
};
using PartitionMessageCodecClass = FlStandardMessageCodecClass;
G_DEFINE_TYPE(PartitionMessageCodec, partition_message_codec,
              fl_standard_message_codec_get_type())

FlValue* ReadPartitionMessageValue(FlStandardMessageCodec* codec, GBytes* bytes,
                                   size_t* offset, int type, GError** error) {
  constexpr int kStandardString = 7;
  if (type == kStandardString) {
    size_t start = *offset;
    uint32_t length;
    if (!fl_standard_message_codec_read_size(codec, bytes, &start, &length,
                                             error)) {
      return nullptr;
    }
    size_t size;
    const auto* data = static_cast<const char*>(g_bytes_get_data(bytes, &size));
    // The stock codec truncates strings at NUL. Keep these inputs non-string
    // so a malformed partition key or ID cannot alias a valid one.
    if (length && start <= size && length <= size - start &&
        memchr(data + start, '\0', length)) {
      *offset = start + length;
      return fl_value_new_null();
    }
  }
  return static_cast<FlStandardMessageCodecClass*>(
             partition_message_codec_parent_class)
      ->read_value_of_type(codec, bytes, offset, type, error);
}

void partition_message_codec_class_init(PartitionMessageCodecClass* klass) {
  klass->read_value_of_type = ReadPartitionMessageValue;
}

void partition_message_codec_init(PartitionMessageCodec*) {}

using Partition = std::pair<std::string, std::string>;

bool ReadPartition(FlValue* value, Partition* partition) {
  if (!value || fl_value_get_type(value) != FL_VALUE_TYPE_MAP ||
      fl_value_get_length(value) != 2) {
    return false;
  }
  const char* space_id = Text(fl_value_lookup_string(value, "spaceId"));
  const char* profile_id = Text(fl_value_lookup_string(value, "profileId"));
  if (!space_id || !*space_id || !g_utf8_validate(space_id, -1, nullptr) ||
      !profile_id || strlen(profile_id) != 32 ||
      strspn(profile_id, "0123456789abcdef") != 32 ||
      strcmp(profile_id, "00000000000000000000000000000000") == 0) {
    return false;
  }
  *partition = {space_id, profile_id};
  return true;
}

void FreeSoupCookies(GList* cookies) {
  if (!cookies) return;
  g_list_free_full(cookies, +[](gpointer item) {
    soup_cookie_free(static_cast<SoupCookie*>(item));
  });
}

std::string SerializeCookies(GList* cookies) {
  std::string out;
  for (GList* node = cookies; node != nullptr; node = node->next) {
    auto* cookie = static_cast<SoupCookie*>(node->data);
    const char* name = cookie ? soup_cookie_get_name(cookie) : nullptr;
    if (!name || !*name) continue;
    const char* value = soup_cookie_get_value(cookie);
    if (!out.empty()) out += "; ";
    out += name;
    out += '=';
    out += value ? value : "";
  }
  if (out.empty()) return out;
  g_autofree char* valid =
      g_utf8_make_valid(out.data(), static_cast<gssize>(out.size()));
  return valid ? std::string(valid) : std::string();
}

std::string ExtractHost(const char* uri) {
  if (!IsWebUrl(uri)) return {};
  g_autoptr(GUri) parsed = g_uri_parse(uri, G_URI_FLAGS_NONE, nullptr);
  if (!parsed) return {};
  const char* host = g_uri_get_host(parsed);
  if (!host || !*host) return {};
  g_autofree char* lowered = g_ascii_strdown(host, -1);
  return lowered ? std::string(lowered) : std::string();
}

std::string CertificateIdentity(GTlsCertificate* certificate) {
  if (!certificate) return {};
  GByteArray* der = nullptr;
  g_object_get(certificate, "certificate", &der, nullptr);
  if (!der) return {};
  std::string identity;
  if (der->data && der->len > 0) {
    identity.assign(reinterpret_cast<const char*>(der->data), der->len);
  }
  g_byte_array_unref(der);
  return identity;
}

bool ReadTlsApproval(FlMethodChannel* channel, GAsyncResult* result) {
  g_autoptr(GError) error = nullptr;
  g_autoptr(FlMethodResponse) response =
      fl_method_channel_invoke_method_finish(channel, result, &error);
  if (!response || error) return false;
  FlValue* value = fl_method_response_get_result(response, &error);
  if (!value || error) return false;
  return fl_value_get_type(value) == FL_VALUE_TYPE_BOOL &&
         fl_value_get_bool(value) == TRUE;
}

GBytes* EncodeEvaluationBody(JSCValue* value) {
  if (!value || jsc_value_is_null(value) || jsc_value_is_undefined(value)) {
    return nullptr;
  }
  if (!jsc_value_is_object(value)) return jsc_value_to_string_as_bytes(value);
  // JavaScript's string coercion drops the array brackets and object fields.
  // The source JSON stage needs the structured value serialized as JSON.
  char* json = jsc_value_to_json(value, 0);
  return json ? g_bytes_new_take(json, strlen(json)) : nullptr;
}

gboolean DenyPermission(WebKitWebView*, WebKitPermissionRequest* request,
                        gpointer) {
  webkit_permission_request_deny(request);
  return TRUE;
}

gboolean CancelFileChooser(WebKitWebView*, WebKitFileChooserRequest* request,
                           gpointer) {
  webkit_file_chooser_request_cancel(request);
  return TRUE;
}

gboolean CancelAuthentication(WebKitWebView*,
                              WebKitAuthenticationRequest* request, gpointer) {
  webkit_authentication_request_cancel(request);
  return TRUE;
}

gboolean DismissDialog(WebKitWebView*, WebKitScriptDialog*, gpointer) {
  // Returning handled with no retained dialog prevents GTK dialogs and leaves
  // WebKit's default (unconfirmed) result in place.
  return TRUE;
}

WebKitWebContext* ConfigureContext(WebKitWebContext* context) {
  webkit_website_data_manager_set_tls_errors_policy(
      webkit_web_context_get_website_data_manager(context),
      WEBKIT_TLS_ERRORS_POLICY_FAIL);
  g_signal_connect(
      context, "download-started",
      G_CALLBACK(+[](WebKitWebContext*, WebKitDownload* download, gpointer) {
        webkit_download_cancel(download);
      }),
      nullptr);
  return context;
}

WebKitWebContext* NewEphemeralContext() {
  return ConfigureContext(webkit_web_context_new_ephemeral());
}

WebKitWebContext* NewPersistentContext(const std::string& profile) {
  const auto data = profile + "/data";
  const auto cache = profile + "/cache";
  const auto cookies = data + "/cookies.sqlite";
  g_autoptr(WebKitWebsiteDataManager) manager = webkit_website_data_manager_new(
      "base-data-directory", data.c_str(), "base-cache-directory", cache.c_str(),
      nullptr);
  webkit_cookie_manager_set_persistent_storage(
      webkit_website_data_manager_get_cookie_manager(manager), cookies.c_str(),
      WEBKIT_COOKIE_PERSISTENT_STORAGE_SQLITE);
  return ConfigureContext(
      webkit_web_context_new_with_website_data_manager(manager));
}

struct Request {
  Partition partition;
  std::string url;
  bool is_inline = false;
  std::string html;
  std::string script;
  SnifferMode sniffer_mode = SnifferMode::kNone;
  std::string sniffer_regex;
  std::string user_agent;
  std::map<std::string, std::string> headers;
  guint delay_ms = 0;
};

const char* ReadRequest(FlValue* args, Request* request) {
  const char* url = Text(fl_value_lookup_string(args, "url"));
  const char* agent = Text(fl_value_lookup_string(args, "userAgent"));
  FlValue* script_value = fl_value_lookup_string(args, "script");
  FlValue* html_value = fl_value_lookup_string(args, "html");
  FlValue* source_value = fl_value_lookup_string(args, "sourceRegex");
  FlValue* override_value = fl_value_lookup_string(args, "overrideUrlRegex");
  const char* script = Text(script_value);
  const char* html = Text(html_value);
  const char* source = Text(source_value);
  const char* override_regex = Text(override_value);
  FlValue* headers = fl_value_lookup_string(args, "headers");
  FlValue* delay = fl_value_lookup_string(args, "delayTime");
  if (!url || !agent || (script_value && !script) || (html_value && !html) ||
      (source_value && !source) || (override_value && !override_regex) ||
      !headers || !delay || fl_value_get_type(headers) != FL_VALUE_TYPE_MAP ||
      fl_value_get_type(delay) != FL_VALUE_TYPE_INT) {
    return "Malformed Linux WebView request";
  }
  if (html && !*html) html = nullptr;
  const char* regex = source ? source : override_regex;
  if (regex && ((source && override_regex) || !*regex || html ||
                (script && *script) || !*url)) {
    return "Linux WebView sniffing requires one regex and a direct HTTP(S) GET "
           "without inline HTML or supplied JavaScript";
  }
  if (!regex && !script) return "Missing Linux WebView script";
  if ((*url && !IsWebUrl(url)) || (!*url && !html)) {
    return "Linux WebView requires an HTTP(S) URL or inline HTML";
  }
  if ((script && strlen(script) > kMaxOptionBytes) ||
      strlen(agent) > kMaxOptionBytes ||
      (html && strlen(html) > kMaxTextBytes) || !IsHeaderValue(agent)) {
    return "Linux WebView request exceeds input limits or has an invalid "
           "User-Agent";
  }
  if (regex && strnlen(regex, kMaxSnifferPatternBytes + 1) >
                   kMaxSnifferPatternBytes) {
    return "Linux WebView sniffer pattern exceeds 4096 UTF-8 bytes";
  }
  request->url = url;
  request->is_inline = html != nullptr;
  if (html) request->html = html;
  if (script) request->script = script;
  if (regex) {
    request->sniffer_mode =
        source ? SnifferMode::kSource : SnifferMode::kOverride;
    request->sniffer_regex = regex;
  }
  request->user_agent = agent;
  request->delay_ms = static_cast<guint>(std::max<int64_t>(
      0,
      std::min<int64_t>(kTimeoutMs - kEvalIntervalMs, fl_value_get_int(delay)) +
          kEvalIntervalMs));
  size_t header_bytes = 0;
  for (size_t i = 0; i < fl_value_get_length(headers); ++i) {
    const char* name = Text(fl_value_get_map_key(headers, i));
    const char* value = Text(fl_value_get_map_value(headers, i));
    if (!name || !value || !IsHeaderName(name) || !IsHeaderValue(value)) {
      return "Invalid Linux WebView request header";
    }
    if (g_ascii_strcasecmp(name, "Cookie") == 0) continue;
    // The engine owns request framing and the User-Agent setting, not source
    // headers. Do not let custom headers change the wire method or framing.
    g_autofree char* lower = g_ascii_strdown(name, -1);
    for (const char* forbidden :
         {"host", "connection", "content-length", "transfer-encoding",
          "upgrade", "user-agent", "cookie2", "proxy-connection"}) {
      if (strcmp(lower, forbidden) == 0) {
        return "Linux WebView does not accept engine-controlled headers";
      }
    }
    header_bytes += strlen(name) + strlen(value);
    if (header_bytes > kMaxOptionBytes)
      return "Linux WebView headers too large";
    if (html) return "Linux WebView inline HTML has no request headers";
    request->headers[lower] = value;
  }
  return nullptr;
}

class Operation;
using Operations = std::map<int64_t, std::shared_ptr<Operation>>;

class Operation : public std::enable_shared_from_this<Operation> {
 public:
  Operation(Operations& operations, FlMethodChannel* channel, int64_t id,
            Request request)
      : operations_(operations),
        channel_(FL_METHOD_CHANNEL(g_object_ref(channel))),
        id_(id),
        request_(std::move(request)) {}

  ~Operation() {
    ClearTimer(&deadline_);
    ClearTimer(&finish_timer_);
    StopEvaluation();
    if (view_) {
      g_signal_handlers_disconnect_by_data(view_, this);
      webkit_web_view_stop_loading(view_);
    }
    if (window_) {
      gtk_widget_destroy(window_);
      g_object_unref(window_);
    }
    for (auto* pending : {create_call_, pending_load_}) {
      if (!pending) continue;
      fl_method_call_respond_error(pending, error_code_, error_message_.c_str(),
                                   nullptr, nullptr);
      g_object_unref(pending);
    }
    // The load reply is the terminal acknowledgement, after releasing the view.
    if (call_) {
      if (result_) {
        fl_method_call_respond_success(call_, result_, nullptr);
      } else {
        fl_method_call_respond_error(call_, error_code_, error_message_.c_str(),
                                     error_details_, nullptr);
      }
      g_object_unref(call_);
    }
    if (result_) fl_value_unref(result_);
    if (error_details_) fl_value_unref(error_details_);
    g_object_unref(channel_);
  }

  SnifferError PrepareSniffer() {
    if (request_.sniffer_mode == SnifferMode::kNone) return {};
#ifdef LIBER_HAS_PCRE2
    return matcher_.Compile(request_.sniffer_regex);
#else
    return {"snifferUnavailable", "Linux WebView sniffers require libpcre2-8"};
#endif
  }

  const Partition& partition() const { return request_.partition; }

  bool durable() const { return durable_; }

  void AwaitCreation(FlMethodCall* call) {
    create_call_ = FL_METHOD_CALL(g_object_ref(call));
  }

  void CompleteCreation(WebKitWebContext* context) {
    durable_ = context && !webkit_web_context_is_ephemeral(context);
    auto* call = std::exchange(create_call_, nullptr);
    if (context) {
      Create(context);
      fl_method_call_respond_success(call, nullptr, nullptr);
    } else {
      fl_method_call_respond_error(call, "profileUnavailable",
                                   "Linux WebView profile is unavailable",
                                   nullptr, nullptr);
      operations_.erase(id_);
    }
    g_object_unref(call);
  }

  void Create(WebKitWebContext* context) {
    // A mapped offscreen container lets WebKit execute page timers without
    // showing a window or parenting the browser into Flutter's widget tree.
    window_ = GTK_WIDGET(g_object_ref_sink(gtk_offscreen_window_new()));
    view_ = WEBKIT_WEB_VIEW(webkit_web_view_new_with_context(context));
    auto* settings = webkit_web_view_get_settings(view_);
    webkit_settings_set_user_agent(settings, request_.user_agent.c_str());
    webkit_settings_set_enable_developer_extras(settings, FALSE);
    webkit_settings_set_allow_file_access_from_file_urls(settings, FALSE);
    webkit_settings_set_allow_universal_access_from_file_urls(settings, FALSE);
    webkit_settings_set_javascript_can_open_windows_automatically(settings,
                                                                  FALSE);
    g_signal_connect(view_, "decide-policy", G_CALLBACK(DecidePolicy), this);
    if (request_.sniffer_mode == SnifferMode::kSource) {
      g_signal_connect(view_, "resource-load-started",
                       G_CALLBACK(ResourceStarted), this);
    }
    g_signal_connect(view_, "load-changed", G_CALLBACK(LoadChanged), this);
    g_signal_connect(view_, "load-failed", G_CALLBACK(LoadFailed), this);
    g_signal_connect(view_, "load-failed-with-tls-errors",
                     G_CALLBACK(TlsFailed), this);
    g_signal_connect(view_, "web-process-terminated", G_CALLBACK(ProcessEnded),
                     this);
    g_signal_connect(view_, "permission-request", G_CALLBACK(DenyPermission),
                     this);
    g_signal_connect(view_, "run-file-chooser", G_CALLBACK(CancelFileChooser),
                     this);
    g_signal_connect(view_, "authenticate", G_CALLBACK(CancelAuthentication),
                     this);
    g_signal_connect(view_, "script-dialog", G_CALLBACK(DismissDialog), this);
    gtk_container_add(GTK_CONTAINER(window_), GTK_WIDGET(view_));
    gtk_widget_show_all(window_);
    deadline_ = g_timeout_add(kTimeoutMs, OnDeadline, this);
  }

  bool AwaitLoad(FlMethodCall* call) {
    if (!view_ || pending_load_ || call_ || finish_timer_) return false;
    pending_load_ = FL_METHOD_CALL(g_object_ref(call));
    return true;
  }

  void BeginLoad() {
    auto* call = std::exchange(pending_load_, nullptr);
    if (!Load(call)) {
      fl_method_call_respond_error(call, error_code_, error_message_.c_str(),
                                   nullptr, nullptr);
    }
    g_object_unref(call);
  }

  bool Load(FlMethodCall* call) {
    if (!view_ || pending_load_ || call_ || finish_timer_) return false;
    call_ = FL_METHOD_CALL(g_object_ref(call));
    if (request_.is_inline) {
      webkit_web_view_load_html(
          view_, request_.html.c_str(),
          request_.url.empty() ? nullptr : request_.url.c_str());
      std::string().swap(request_.html);
    } else {
      IssueInitialRequest();
    }
    return true;
  }

  void Cancel() {
    StopEvaluation();
    if (result_) fl_value_unref(std::exchange(result_, nullptr));
    if (error_details_) fl_value_unref(std::exchange(error_details_, nullptr));
    error_code_ = "cancelled";
    error_message_ = "Linux WebView cancelled";
  }

 private:
  struct Evaluation {
    std::weak_ptr<Operation> operation;
    uint64_t navigation;
  };

  struct PendingTlsCheck {
    PendingTlsCheck(std::weak_ptr<Operation> operation, std::string uri,
                    std::string host, std::string cert_id,
                    GTlsCertificate* cert)
        : operation(std::move(operation)),
          uri(std::move(uri)),
          host(std::move(host)),
          cert_id(std::move(cert_id)),
          cert(G_TLS_CERTIFICATE(g_object_ref(cert))) {}
    ~PendingTlsCheck() {
      if (cert) g_object_unref(cert);
    }
    PendingTlsCheck(const PendingTlsCheck&) = delete;
    PendingTlsCheck& operator=(const PendingTlsCheck&) = delete;

    std::weak_ptr<Operation> operation;
    std::string uri;
    std::string host;
    std::string cert_id;
    GTlsCertificate* cert;
  };

  struct PendingCookieRead {
    PendingCookieRead(std::weak_ptr<Operation> operation, std::string url,
                      GBytes* body, bool redirected)
        : operation(std::move(operation)),
          url(std::move(url)),
          body(g_bytes_ref(body)),
          redirected(redirected) {}
    ~PendingCookieRead() {
      if (body) g_bytes_unref(body);
    }
    PendingCookieRead(const PendingCookieRead&) = delete;
    PendingCookieRead& operator=(const PendingCookieRead&) = delete;

    std::weak_ptr<Operation> operation;
    std::string url;
    GBytes* body;
    bool redirected;
  };

  static void ClearTimer(guint* timer) {
    if (*timer) g_source_remove(std::exchange(*timer, 0));
  }

  void IssueInitialRequest() {
    g_autoptr(WebKitURIRequest) request =
        webkit_uri_request_new(request_.url.c_str());
    auto* headers = webkit_uri_request_get_http_headers(request);
    if (!headers) {
      Fail("invalidRequest", "WebKitGTK could not create an HTTP(S) request");
      return;
    }
    for (const auto& header : request_.headers) {
      soup_message_headers_replace(headers, header.first.c_str(),
                                   header.second.c_str());
    }
    webkit_web_view_load_request(view_, request);
  }

  void StopEvaluation() {
    ClearTimer(&eval_timer_);
    if (eval_cancellable_) {
      g_cancellable_cancel(eval_cancellable_);
      g_clear_object(&eval_cancellable_);
    }
    if (cookie_cancellable_) {
      g_cancellable_cancel(cookie_cancellable_);
      g_clear_object(&cookie_cancellable_);
    }
    if (tls_cancellable_) {
      g_cancellable_cancel(tls_cancellable_);
      g_clear_object(&tls_cancellable_);
    }
    tls_pending_ = false;
  }

  void Finish() {
    ClearTimer(&deadline_);
    StopEvaluation();
    // Don't destroy the emitting WebView from inside a policy or load signal.
    finish_timer_ = g_idle_add_full(
        G_PRIORITY_DEFAULT,
        [](gpointer data) -> gboolean {
          auto* self = static_cast<Operation*>(data);
          self->finish_timer_ = 0;
          const int64_t id = self->id_;
          self->operations_.erase(id);
          return G_SOURCE_REMOVE;
        },
        this, nullptr);
  }

  void FinishWithBody(const std::string& uri, GBytes* body, bool redirected,
                      const std::string* cookies) {
    if (finish_timer_) return;
    gsize length = 0;
    const auto* raw =
        static_cast<const uint8_t*>(g_bytes_get_data(body, &length));
    const auto* bytes =
        raw ? raw : reinterpret_cast<const uint8_t*>("");
    result_ = fl_value_new_map();
    fl_value_set_string_take(result_, "url", fl_value_new_string(uri.c_str()));
    fl_value_set_string_take(result_, "body",
                             fl_value_new_uint8_list(bytes, length));
    fl_value_set_string_take(result_, "redirected",
                             fl_value_new_bool(redirected));
    if (cookies) {
      fl_value_set_string_take(result_, "cookies",
                               fl_value_new_string(cookies->c_str()));
    }
    Finish();
  }

  void Fail(const char* code, const char* message,
            const char* details = nullptr) {
    if (finish_timer_) return;
    if (result_) fl_value_unref(std::exchange(result_, nullptr));
    if (error_details_) fl_value_unref(std::exchange(error_details_, nullptr));
    error_code_ = code;
    error_message_ = message;
    if (details && *details) error_details_ = fl_value_new_string(details);
    Finish();
  }

  static gboolean OnDeadline(gpointer data) {
    auto* self = static_cast<Operation*>(data);
    self->deadline_ = 0;
    self->Fail("timeout", "Linux WebView timed out");
    return G_SOURCE_REMOVE;
  }

  // Returns true for any terminal outcome. An override must ignore the
  // decision even on a matcher failure: the candidate could not be ruled out.
  bool TrySniff(const char* url, size_t length) {
    if (!call_ || finish_timer_) return false;
    if (length > kMaxSnifferUrlBytes) {
      Fail("snifferLimit", "Linux WebView sniffer URL exceeds 8192 UTF-8 bytes");
      return true;
    }
#ifdef LIBER_HAS_PCRE2
    switch (matcher_.Match(url, length)) {
      case WholeUrlMatcher::Outcome::kNoMatch:
        return false;
      case WholeUrlMatcher::Outcome::kLimit:
        Fail("snifferLimit", "Linux WebView sniffer exceeded its match limits");
        return true;
      case WholeUrlMatcher::Outcome::kError:
        Fail("snifferMatcherFailure", "Linux WebView PCRE2 match failed");
        return true;
      case WholeUrlMatcher::Outcome::kMatch:
        result_ = fl_value_new_map();
        fl_value_set_string_take(result_, "url",
                                 fl_value_new_string(request_.url.c_str()));
        fl_value_set_string_take(
            result_, "body",
            fl_value_new_uint8_list(reinterpret_cast<const uint8_t*>(url),
                                    length));
        fl_value_set_string_take(result_, "redirected",
                                 fl_value_new_bool(FALSE));
        Finish();
        return true;
    }
#endif
    return false;
  }

  static void ResourceStarted(WebKitWebView*, WebKitWebResource*,
                              WebKitURIRequest* request, gpointer data) {
    auto* self = static_cast<Operation*>(data);
    if (!self->call_ || self->finish_timer_ || self->completing_) return;
    const char* url = webkit_uri_request_get_uri(request);
    const size_t length = SnifferCandidateLength(url);
    if (length) self->TrySniff(url, length);
  }

  static gboolean DecidePolicy(WebKitWebView*, WebKitPolicyDecision* decision,
                               WebKitPolicyDecisionType type, gpointer data) {
    auto* self = static_cast<Operation*>(data);
    if (self->finish_timer_ || self->completing_ ||
        type == WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION) {
      webkit_policy_decision_ignore(decision);
      return TRUE;
    }
    if (type == WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION) {
      auto* action = webkit_navigation_policy_decision_get_navigation_action(
          WEBKIT_NAVIGATION_POLICY_DECISION(decision));
      auto* request = webkit_navigation_action_get_request(action);
      const char* url = webkit_uri_request_get_uri(request);
      const auto navigation_type =
          webkit_navigation_action_get_navigation_type(action);
      if (self->call_ &&
          self->request_.sniffer_mode == SnifferMode::kOverride &&
          self->initial_document_committed_ &&
          !webkit_navigation_action_is_redirect(action) &&
          (navigation_type == WEBKIT_NAVIGATION_TYPE_OTHER ||
           navigation_type == WEBKIT_NAVIGATION_TYPE_LINK_CLICKED)) {
        // Classify eligible callbacks before the generic URL policy so its
        // larger size cutoff cannot hide a sniffer limit failure.
        const size_t length = SnifferCandidateLength(url);
        if (length) {
          if (self->TrySniff(url, length)) {
            // TrySniff latched the result before ignore can emit load failures.
            webkit_policy_decision_ignore(decision);
            return TRUE;
          }
          return FALSE;  // A validated HTTP(S) nonmatch uses WebKit's default.
        }
      }
      // about:blank is browser-internal, including the no-base inline load.
      if (!IsWebUrl(url) && g_strcmp0(url, "about:blank") != 0) {
        webkit_policy_decision_ignore(decision);
        return TRUE;
      }
    } else if (type == WEBKIT_POLICY_DECISION_TYPE_RESPONSE) {
      auto* response = WEBKIT_RESPONSE_POLICY_DECISION(decision);
      auto* headers = webkit_uri_response_get_http_headers(
          webkit_response_policy_decision_get_response(response));
      g_autofree char* disposition = nullptr;
      if (headers) {
        soup_message_headers_get_content_disposition(headers, &disposition,
                                                     nullptr);
      }
      if (!webkit_response_policy_decision_is_mime_type_supported(response) ||
          (disposition && g_ascii_strcasecmp(disposition, "attachment") == 0)) {
        webkit_policy_decision_ignore(decision);
        if (webkit_response_policy_decision_is_main_frame_main_resource(
                response)) {
          self->Fail("unsupportedDocument",
                     "Linux WebView does not open downloads");
        }
        return TRUE;
      }
    }
    return FALSE;
  }

  bool IsPageUrl(const char* uri) const {
    return IsWebUrl(uri) || (request_.is_inline && request_.url.empty() &&
                             g_strcmp0(uri, "about:blank") == 0);
  }

  static void LoadChanged(WebKitWebView* view, WebKitLoadEvent event,
                          gpointer data) {
    auto* self = static_cast<Operation*>(data);
    if (!self->call_ || self->finish_timer_ || self->completing_ ||
        self->tls_pending_) {
      return;
    }
    const char* uri = webkit_web_view_get_uri(view);
    switch (event) {
      case WEBKIT_LOAD_STARTED:
        ++self->navigation_;
        self->StopEvaluation();
        self->committed_ = false;
        self->load_failed_ = false;
        break;
      case WEBKIT_LOAD_REDIRECTED:
        self->redirected_ = true;
        break;
      case WEBKIT_LOAD_COMMITTED:
        if (!self->IsPageUrl(uri)) {
          self->Fail("blockedNavigation",
                     "Linux WebView committed a non-HTTP(S) URL");
          return;
        }
        if (!self->previous_url_.empty() && self->previous_url_ != uri) {
          self->redirected_ = true;
        }
        self->previous_url_ = uri;
        self->committed_ = true;
        // The programmatic bootstrap must proceed even if its URL matches.
        // Once committed, later page actions may legitimately use that URL.
        self->initial_document_committed_ = true;
        self->request_.headers.clear();
        break;
      case WEBKIT_LOAD_FINISHED:
        // Render committed HTTP failures (e.g. 404/500) as documents. A
        // network failure also delivers FINISHED, but must never evaluate.
        if (self->request_.sniffer_mode == SnifferMode::kNone &&
            self->committed_ && !self->load_failed_) {
          self->ScheduleEvaluation(self->request_.delay_ms);
        }
        break;
    }
  }

  static gboolean LoadFailed(WebKitWebView*, WebKitLoadEvent, const gchar*,
                             GError* error, gpointer data) {
    auto* self = static_cast<Operation*>(data);
    if (self->finish_timer_ || self->completing_ || self->tls_pending_) {
      return TRUE;
    }
    self->load_failed_ = true;
    // A superseding navigation can cancel the previous load; its STARTED will
    // reset the generation and only the newly committed page can be evaluated.
    if (!g_error_matches(error, WEBKIT_NETWORK_ERROR,
                         WEBKIT_NETWORK_ERROR_CANCELLED) &&
        !g_error_matches(
            error, WEBKIT_POLICY_ERROR,
            WEBKIT_POLICY_ERROR_FRAME_LOAD_INTERRUPTED_BY_POLICY_CHANGE)) {
      self->Fail("networkFailure", "Linux WebView could not load the page");
    }
    return TRUE;  // Never substitute a native error page for a network failure.
  }

  static void OnTlsChecked(GObject* object, GAsyncResult* result,
                           gpointer data) {
    std::unique_ptr<PendingTlsCheck> pending(
        static_cast<PendingTlsCheck*>(data));
    const bool approved = ReadTlsApproval(FL_METHOD_CHANNEL(object), result);
    auto self = pending->operation.lock();
    if (!self || self->finish_timer_ || self->completing_ || !self->view_) {
      return;
    }
    g_clear_object(&self->tls_cancellable_);
    self->tls_pending_ = false;
    if (!approved) {
      std::string message =
          "Linux WebView rejected the server certificate for " + pending->host;
      self->Fail("tlsRejected", message.c_str(), pending->host.c_str());
      return;
    }
    auto* context = webkit_web_view_get_context(self->view_);
    if (!context) {
      std::string message =
          "Linux WebView rejected the server certificate for " + pending->host;
      self->Fail("tlsRejected", message.c_str(), pending->host.c_str());
      return;
    }
    webkit_web_context_allow_tls_certificate_for_host(context, pending->cert,
                                                      pending->host.c_str());
    self->retried_tls_.emplace(pending->host, pending->cert_id);
    self->load_failed_ = false;
    if (!self->request_.is_inline && !self->initial_document_committed_ &&
        !self->redirected_ &&
        pending->host == ExtractHost(self->request_.url.c_str())) {
      self->IssueInitialRequest();
    } else {
      webkit_web_view_load_uri(self->view_, pending->uri.c_str());
    }
  }

  static gboolean TlsFailed(WebKitWebView*, const gchar* uri,
                            GTlsCertificate* certificate, GTlsCertificateFlags,
                            gpointer data) {
    auto* self = static_cast<Operation*>(data);
    if (self->finish_timer_ || self->completing_ || self->tls_pending_ ||
        !self->call_) {
      return TRUE;
    }
    self->load_failed_ = true;
    const std::string host = ExtractHost(uri);
    if (host.empty() || !certificate) {
      self->Fail("tlsRejected", "Linux WebView rejected the server certificate");
      return TRUE;
    }
    const std::string cert_id = CertificateIdentity(certificate);
    if (self->retried_tls_.size() >= kMaxTlsRetries ||
        self->retried_tls_.count({host, cert_id}) > 0) {
      std::string message =
          "Linux WebView rejected the server certificate for " + host;
      self->Fail("tlsRejected", message.c_str(), host.c_str());
      return TRUE;
    }
    self->tls_pending_ = true;
    self->tls_cancellable_ = g_cancellable_new();
    g_autoptr(FlValue) args = fl_value_new_map();
    fl_value_set_string_take(args, "id", fl_value_new_int(self->id_));
    fl_value_set_string_take(args, "host", fl_value_new_string(host.c_str()));
    fl_method_channel_invoke_method(
        self->channel_, "checkTlsException", args, self->tls_cancellable_,
        OnTlsChecked,
        new PendingTlsCheck(self->shared_from_this(), uri, host, cert_id,
                            certificate));
    return TRUE;
  }

  static void ProcessEnded(WebKitWebView*, WebKitWebProcessTerminationReason,
                           gpointer data) {
    static_cast<Operation*>(data)->Fail("rendererFailure",
                                        "Linux WebView renderer terminated");
  }

  void ScheduleEvaluation(guint delay_ms) {
    ClearTimer(&eval_timer_);
    eval_timer_ = g_timeout_add(
        delay_ms,
        [](gpointer data) -> gboolean {
          auto* self = static_cast<Operation*>(data);
          self->eval_timer_ = 0;
          self->eval_cancellable_ = g_cancellable_new();
          webkit_web_view_evaluate_javascript(
              self->view_, self->request_.script.c_str(), -1, nullptr, nullptr,
              self->eval_cancellable_, Evaluated,
              new Evaluation{self->shared_from_this(), self->navigation_});
          return G_SOURCE_REMOVE;
        },
        this);
  }

  static void CookiesRead(GObject* object, GAsyncResult* result,
                          gpointer data) {
    std::unique_ptr<PendingCookieRead> pending(
        static_cast<PendingCookieRead*>(data));
    g_autoptr(GError) error = nullptr;
    GList* cookies = webkit_cookie_manager_get_cookies_finish(
        WEBKIT_COOKIE_MANAGER(object), result, &error);
    auto self = pending->operation.lock();
    if (!self || self->finish_timer_) {
      FreeSoupCookies(cookies);
      return;
    }
    g_clear_object(&self->cookie_cancellable_);
    if (error) {
      FreeSoupCookies(cookies);
      self->FinishWithBody(pending->url, pending->body, pending->redirected,
                           nullptr);
      return;
    }
    const std::string serialized = SerializeCookies(cookies);
    FreeSoupCookies(cookies);
    self->FinishWithBody(pending->url, pending->body, pending->redirected,
                         &serialized);
  }

  static void Evaluated(GObject* object, GAsyncResult* result, gpointer data) {
    std::unique_ptr<Evaluation> evaluation(static_cast<Evaluation*>(data));
    g_autoptr(JSCValue) value = webkit_web_view_evaluate_javascript_finish(
        WEBKIT_WEB_VIEW(object), result, nullptr);
    auto self = evaluation->operation.lock();
    if (!self || self->finish_timer_ || self->completing_ ||
        evaluation->navigation != self->navigation_)
      return;
    g_clear_object(&self->eval_cancellable_);
    g_autoptr(GBytes) body = EncodeEvaluationBody(value);
    if (!body) {
      if (self->retries_++ < kEvalRetries) {
        self->ScheduleEvaluation(kEvalIntervalMs);
      } else {
        self->Fail("jsTimeout",
                   "Linux WebView JavaScript exhausted its retry budget");
      }
      return;
    }
    gsize length = 0;
    g_bytes_get_data(body, &length);
    if (length > kMaxTextBytes) {
      self->Fail("resultTooLarge", "Linux WebView result exceeds 8 MiB");
      return;
    }
    const char* uri = webkit_web_view_get_uri(self->view_);
    if (!self->IsPageUrl(uri)) {
      self->Fail("blockedNavigation",
                 "Linux WebView result requires an HTTP(S) URL");
      return;
    }
    if (!IsWebUrl(uri)) {
      self->FinishWithBody(uri, body, self->redirected_, nullptr);
      return;
    }
    auto* context = webkit_web_view_get_context(self->view_);
    auto* data_manager =
        context ? webkit_web_context_get_website_data_manager(context)
                : nullptr;
    auto* cookie_manager =
        data_manager
            ? webkit_website_data_manager_get_cookie_manager(data_manager)
            : nullptr;
    if (!cookie_manager) {
      self->FinishWithBody(uri, body, self->redirected_, nullptr);
      return;
    }
    self->completing_ = true;
    self->ClearTimer(&self->eval_timer_);
    self->cookie_cancellable_ = g_cancellable_new();
    webkit_cookie_manager_get_cookies(
        cookie_manager, uri, self->cookie_cancellable_, CookiesRead,
        new PendingCookieRead(self->shared_from_this(), uri, body,
                              self->redirected_));
  }

  Operations& operations_;
  FlMethodChannel* channel_;
  const int64_t id_;
  Request request_;
#ifdef LIBER_HAS_PCRE2
  WholeUrlMatcher matcher_;
#endif
  GtkWidget* window_ = nullptr;
  WebKitWebView* view_ = nullptr;  // Owned by window_.
  FlMethodCall* create_call_ = nullptr;
  FlMethodCall* pending_load_ = nullptr;
  FlMethodCall* call_ = nullptr;
  bool durable_ = false;
  GCancellable* eval_cancellable_ = nullptr;
  GCancellable* cookie_cancellable_ = nullptr;
  GCancellable* tls_cancellable_ = nullptr;
  guint deadline_ = 0;
  guint eval_timer_ = 0;
  guint finish_timer_ = 0;
  uint64_t navigation_ = 0;
  int retries_ = 0;
  bool committed_ = false;
  bool initial_document_committed_ = false;
  bool load_failed_ = false;
  bool redirected_ = false;
  bool completing_ = false;
  bool tls_pending_ = false;
  std::set<std::pair<std::string, std::string>> retried_tls_;
  std::string previous_url_;
  FlValue* result_ = nullptr;
  FlValue* error_details_ = nullptr;
  const char* error_code_ = "cancelled";
  std::string error_message_ = "Linux WebView cancelled";
};

struct HatchRequest {
  Partition partition;
  std::string url;
  std::string title;
  std::string user_agent;
  std::map<std::string, std::string> headers;
  bool waits = false;
  bool refetch_after_success = false;
  std::string done_label;
  std::string close_label;
};

const char* ReadHatchRequest(FlValue* args, HatchRequest* request) {
  const char* url = Text(fl_value_lookup_string(args, "url"));
  const char* title = Text(fl_value_lookup_string(args, "title"));
  const char* agent = Text(fl_value_lookup_string(args, "userAgent"));
  const char* done_label = Text(fl_value_lookup_string(args, "doneLabel"));
  const char* close_label = Text(fl_value_lookup_string(args, "closeLabel"));
  FlValue* headers = fl_value_lookup_string(args, "headers");
  FlValue* waits = fl_value_lookup_string(args, "waits");
  FlValue* refetch = fl_value_lookup_string(args, "refetchAfterSuccess");
  if (!url || !title || !agent || !done_label || !close_label || !headers ||
      !waits || !refetch || fl_value_get_type(headers) != FL_VALUE_TYPE_MAP ||
      fl_value_get_type(waits) != FL_VALUE_TYPE_BOOL ||
      fl_value_get_type(refetch) != FL_VALUE_TYPE_BOOL) {
    return "Malformed Linux hatch request";
  }
  if (!IsWebUrl(url)) {
    return "Linux hatch requires an HTTP(S) URL";
  }
  if (strlen(title) > kMaxOptionBytes || strlen(agent) > kMaxOptionBytes ||
      strlen(done_label) > kMaxOptionBytes ||
      strlen(close_label) > kMaxOptionBytes || !IsHeaderValue(agent) ||
      !g_utf8_validate(title, -1, nullptr) ||
      !g_utf8_validate(done_label, -1, nullptr) ||
      !g_utf8_validate(close_label, -1, nullptr)) {
    return "Linux hatch request exceeds input limits or has invalid text";
  }
  request->url = url;
  request->title = title;
  request->user_agent = agent;
  request->waits = fl_value_get_bool(waits) == TRUE;
  request->refetch_after_success = fl_value_get_bool(refetch) == TRUE;
  request->done_label = done_label;
  request->close_label = close_label;
  size_t header_bytes = 0;
  for (size_t i = 0; i < fl_value_get_length(headers); ++i) {
    const char* name = Text(fl_value_get_map_key(headers, i));
    const char* value = Text(fl_value_get_map_value(headers, i));
    if (!name || !value || !IsHeaderName(name) || !IsHeaderValue(value)) {
      return "Invalid Linux hatch request header";
    }
    if (g_ascii_strcasecmp(name, "Cookie") == 0) continue;
    g_autofree char* lower = g_ascii_strdown(name, -1);
    for (const char* forbidden :
         {"host", "connection", "content-length", "transfer-encoding",
          "upgrade", "user-agent", "cookie2", "proxy-connection"}) {
      if (strcmp(lower, forbidden) == 0) {
        return "Linux hatch does not accept engine-controlled headers";
      }
    }
    header_bytes += strlen(name) + strlen(value);
    if (header_bytes > kMaxOptionBytes) {
      return "Linux hatch headers too large";
    }
    request->headers[lower] = value;
  }
  return nullptr;
}

class HatchWindow;
using HatchWindows = std::map<int64_t, std::shared_ptr<HatchWindow>>;

class HatchWindow : public std::enable_shared_from_this<HatchWindow> {
 public:
  HatchWindow(HatchWindows& windows, FlMethodChannel* channel, int64_t id,
              HatchRequest request)
      : windows_(windows),
        channel_(FL_METHOD_CHANNEL(g_object_ref(channel))),
        id_(id),
        request_(std::move(request)) {}

  ~HatchWindow() {
    ClearTimer(&finish_timer_);
    StopAsync();
    if (done_button_) {
      g_signal_handlers_disconnect_by_data(done_button_, this);
      done_button_ = nullptr;
    }
    if (close_button_) {
      g_signal_handlers_disconnect_by_data(close_button_, this);
      close_button_ = nullptr;
    }
    if (view_) {
      g_signal_handlers_disconnect_by_data(view_, this);
      webkit_web_view_stop_loading(view_);
      view_ = nullptr;
    }
    if (window_) {
      g_signal_handlers_disconnect_by_data(window_, this);
      gtk_widget_destroy(window_);
      g_object_unref(window_);
      window_ = nullptr;
    }
    if (open_call_) {
      fl_method_call_respond_error(open_call_, "cancelled",
                                   "Linux hatch window cancelled", nullptr,
                                   nullptr);
      g_object_unref(open_call_);
      open_call_ = nullptr;
    }
    g_object_unref(channel_);
  }

  const Partition& partition() const { return request_.partition; }

  bool durable() const { return durable_; }

  void AwaitOpen(FlMethodCall* call) {
    open_call_ = FL_METHOD_CALL(g_object_ref(call));
  }

  void CompleteOpen(WebKitWebContext* context) {
    durable_ = context && !webkit_web_context_is_ephemeral(context);
    auto* call = std::exchange(open_call_, nullptr);
    if (context) {
      CreateAndShow(context);
      fl_method_call_respond_success(call, nullptr, nullptr);
    } else {
      fl_method_call_respond_error(call, "profileUnavailable",
                                   "Linux WebView profile is unavailable",
                                   nullptr, nullptr);
      windows_.erase(id_);
    }
    g_object_unref(call);
  }

  void CreateAndShow(WebKitWebContext* context) {
    // Independent top-level window (never transient_for the Flutter main
    // window) so Flutter's shared TLS confirmation dialog can be presented
    // in front without the GTK hatch window covering it.
    window_ = GTK_WIDGET(g_object_ref_sink(gtk_window_new(GTK_WINDOW_TOPLEVEL)));
    gtk_window_set_default_size(GTK_WINDOW(window_), 1024, 720);
    gtk_window_set_title(GTK_WINDOW(window_), request_.title.c_str());

    GtkWidget* root = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    GtkWidget* bar = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    gtk_container_set_border_width(GTK_CONTAINER(bar), 8);

    url_label_ = gtk_label_new(request_.url.c_str());
    gtk_label_set_ellipsize(GTK_LABEL(url_label_), PANGO_ELLIPSIZE_END);
    gtk_label_set_xalign(GTK_LABEL(url_label_), 0.0f);
    gtk_box_pack_start(GTK_BOX(bar), url_label_, TRUE, TRUE, 0);

    if (request_.waits) {
      done_button_ = gtk_button_new_with_label(request_.done_label.c_str());
      gtk_style_context_add_class(gtk_widget_get_style_context(done_button_),
                                  GTK_STYLE_CLASS_SUGGESTED_ACTION);
      g_signal_connect(done_button_, "clicked", G_CALLBACK(OnDoneClicked), this);
      gtk_box_pack_start(GTK_BOX(bar), done_button_, FALSE, FALSE, 0);
    }

    close_button_ = gtk_button_new_with_label(request_.close_label.c_str());
    g_signal_connect(close_button_, "clicked", G_CALLBACK(OnCloseClicked), this);
    gtk_box_pack_start(GTK_BOX(bar), close_button_, FALSE, FALSE, 0);

    view_ = WEBKIT_WEB_VIEW(webkit_web_view_new_with_context(context));
    auto* settings = webkit_web_view_get_settings(view_);
    webkit_settings_set_user_agent(settings, request_.user_agent.c_str());
    webkit_settings_set_enable_developer_extras(settings, FALSE);
    webkit_settings_set_allow_file_access_from_file_urls(settings, FALSE);
    webkit_settings_set_allow_universal_access_from_file_urls(settings, FALSE);
    webkit_settings_set_javascript_can_open_windows_automatically(settings,
                                                                  FALSE);
    g_signal_connect(view_, "decide-policy", G_CALLBACK(DecidePolicy), this);
    g_signal_connect(view_, "load-changed", G_CALLBACK(LoadChanged), this);
    g_signal_connect(view_, "load-failed", G_CALLBACK(LoadFailed), this);
    g_signal_connect(view_, "load-failed-with-tls-errors",
                     G_CALLBACK(TlsFailed), this);
    g_signal_connect(view_, "notify::title", G_CALLBACK(TitleChanged), this);
    g_signal_connect(view_, "web-process-terminated", G_CALLBACK(ProcessEnded),
                     this);
    g_signal_connect(view_, "permission-request", G_CALLBACK(DenyPermission),
                     this);
    g_signal_connect(view_, "run-file-chooser", G_CALLBACK(CancelFileChooser),
                     this);
    g_signal_connect(view_, "authenticate", G_CALLBACK(CancelAuthentication),
                     this);
    g_signal_connect(view_, "script-dialog", G_CALLBACK(DismissDialog), this);
    g_signal_connect(window_, "delete-event", G_CALLBACK(OnDeleteEvent), this);

    gtk_box_pack_start(GTK_BOX(root), bar, FALSE, FALSE, 0);
    gtk_box_pack_start(GTK_BOX(root),
                       gtk_separator_new(GTK_ORIENTATION_HORIZONTAL), FALSE,
                       FALSE, 0);
    gtk_box_pack_start(GTK_BOX(root), GTK_WIDGET(view_), TRUE, TRUE, 0);
    gtk_container_add(GTK_CONTAINER(window_), root);
    gtk_widget_show_all(window_);
    gtk_window_present(GTK_WINDOW(window_));
    IssueInitialRequest();
  }

  void Submit() {
    if (!request_.waits || closing_ || submitting_ || !view_) return;
    submitting_ = true;
    if (done_button_) gtk_widget_set_sensitive(done_button_, FALSE);
    StopAsync();
    const char* raw_uri = webkit_web_view_get_uri(view_);
    std::string uri = raw_uri ? raw_uri : "";
    if (!request_.refetch_after_success) {
      eval_cancellable_ = g_cancellable_new();
      webkit_web_view_evaluate_javascript(
          view_, "document.documentElement.outerHTML", -1, nullptr, nullptr,
          eval_cancellable_, OnSubmitEvaluated,
          new PendingSubmitEval{shared_from_this(), std::move(uri)});
      return;
    }
    FinishSubmitWithCookies(uri, "");
  }

  void CancelByDart() {
    closing_ = true;
    completion_sent_ = true;
    StopAsync();
  }

  void CancelForProfileChange() {
    if (closing_) return;
    closing_ = true;
    StopAsync();
    SendCompletion("cancelled", nullptr, nullptr, nullptr);
  }

 private:
  struct PendingTlsConfirm {
    PendingTlsConfirm(std::weak_ptr<HatchWindow> window, std::string uri,
                      std::string host, std::string cert_id,
                      GTlsCertificate* cert)
        : window(std::move(window)),
          uri(std::move(uri)),
          host(std::move(host)),
          cert_id(std::move(cert_id)),
          cert(G_TLS_CERTIFICATE(g_object_ref(cert))) {}
    ~PendingTlsConfirm() {
      if (cert) g_object_unref(cert);
    }
    PendingTlsConfirm(const PendingTlsConfirm&) = delete;
    PendingTlsConfirm& operator=(const PendingTlsConfirm&) = delete;

    std::weak_ptr<HatchWindow> window;
    std::string uri;
    std::string host;
    std::string cert_id;
    GTlsCertificate* cert;
  };

  struct PendingPageCookies {
    PendingPageCookies(std::weak_ptr<HatchWindow> window, std::string url,
                       GCancellable* cancellable)
        : window(std::move(window)),
          url(std::move(url)),
          cancellable(G_CANCELLABLE(g_object_ref(cancellable))) {}
    ~PendingPageCookies() {
      if (cancellable) g_object_unref(cancellable);
    }
    PendingPageCookies(const PendingPageCookies&) = delete;
    PendingPageCookies& operator=(const PendingPageCookies&) = delete;

    std::weak_ptr<HatchWindow> window;
    std::string url;
    GCancellable* cancellable;
  };

  struct PendingSubmitEval {
    std::weak_ptr<HatchWindow> window;
    std::string url;
  };

  struct PendingSubmitCookies {
    std::weak_ptr<HatchWindow> window;
    std::string url;
    std::string html;
  };

  static void ClearTimer(guint* timer) {
    if (*timer) g_source_remove(std::exchange(*timer, 0));
  }

  void StopAsync() {
    if (eval_cancellable_) {
      g_cancellable_cancel(eval_cancellable_);
      g_clear_object(&eval_cancellable_);
    }
    if (cookie_cancellable_) {
      g_cancellable_cancel(cookie_cancellable_);
      g_clear_object(&cookie_cancellable_);
    }
    if (tls_cancellable_) {
      g_cancellable_cancel(tls_cancellable_);
      g_clear_object(&tls_cancellable_);
    }
    tls_pending_ = false;
  }

  void IssueInitialRequest() {
    g_autoptr(WebKitURIRequest) request =
        webkit_uri_request_new(request_.url.c_str());
    auto* headers = webkit_uri_request_get_http_headers(request);
    if (headers) {
      for (const auto& header : request_.headers) {
        soup_message_headers_replace(headers, header.first.c_str(),
                                     header.second.c_str());
      }
    }
    webkit_web_view_load_request(view_, request);
  }

  void UpdateUrlLabel(const char* uri) {
    if (!url_label_ || !uri || !*uri) return;
    if (g_utf8_validate(uri, -1, nullptr)) {
      gtk_label_set_text(GTK_LABEL(url_label_), uri);
    }
  }

  void SendCompletion(const char* outcome, const std::string* html,
                      const std::string* url, const std::string* cookies) {
    if (completion_sent_) return;
    completion_sent_ = true;
    g_autoptr(FlValue) payload = fl_value_new_map();
    fl_value_set_string_take(payload, "id", fl_value_new_int(id_));
    fl_value_set_string_take(payload, "outcome", fl_value_new_string(outcome));
    if (html) {
      fl_value_set_string_take(payload, "html",
                               fl_value_new_string(html->c_str()));
    }
    if (url) {
      fl_value_set_string_take(payload, "url",
                               fl_value_new_string(url->c_str()));
    }
    if (cookies) {
      fl_value_set_string_take(payload, "cookies",
                               fl_value_new_string(cookies->c_str()));
    }
    fl_method_channel_invoke_method(channel_, "hatchCompleted", payload,
                                    nullptr, nullptr, nullptr);
  }

  void ScheduleDestroy() {
    if (finish_timer_) return;
    closing_ = true;
    StopAsync();
    finish_timer_ = g_idle_add_full(
        G_PRIORITY_DEFAULT,
        [](gpointer data) -> gboolean {
          auto* self = static_cast<HatchWindow*>(data);
          self->finish_timer_ = 0;
          const int64_t id = self->id_;
          self->windows_.erase(id);
          return G_SOURCE_REMOVE;
        },
        this, nullptr);
  }

  void RequestClose(const char* outcome) {
    if (closing_) return;
    closing_ = true;
    StopAsync();
    SendCompletion(outcome, nullptr, nullptr, nullptr);
    ScheduleDestroy();
  }

  WebKitCookieManager* CookieManager() const {
    if (!view_) return nullptr;
    auto* context = webkit_web_view_get_context(view_);
    auto* data_manager =
        context ? webkit_web_context_get_website_data_manager(context)
                : nullptr;
    return data_manager
               ? webkit_website_data_manager_get_cookie_manager(data_manager)
               : nullptr;
  }

  void ReadPageCookiesAsync(const char* uri) {
    auto* cookie_manager = CookieManager();
    if (!cookie_manager) return;
    if (cookie_cancellable_) {
      g_cancellable_cancel(cookie_cancellable_);
      g_clear_object(&cookie_cancellable_);
    }
    cookie_cancellable_ = g_cancellable_new();
    webkit_cookie_manager_get_cookies(
        cookie_manager, uri, cookie_cancellable_, OnPageCookiesRead,
        new PendingPageCookies(shared_from_this(), uri, cookie_cancellable_));
  }

  void FinishSubmitWithCookies(const std::string& uri, std::string html) {
    if (closing_) return;
    auto* cookie_manager = CookieManager();
    if (!load_failed_ && IsWebUrl(uri.c_str()) && cookie_manager) {
      cookie_cancellable_ = g_cancellable_new();
      webkit_cookie_manager_get_cookies(
          cookie_manager, uri.c_str(), cookie_cancellable_, OnSubmitCookiesRead,
          new PendingSubmitCookies{shared_from_this(), uri, std::move(html)});
      return;
    }
    SendCompletion("answered", &html, nullptr, nullptr);
    ScheduleDestroy();
  }

  static void OnDoneClicked(GtkButton*, gpointer data) {
    static_cast<HatchWindow*>(data)->Submit();
  }

  static void OnCloseClicked(GtkButton*, gpointer data) {
    static_cast<HatchWindow*>(data)->RequestClose("closed");
  }

  static gboolean OnDeleteEvent(GtkWidget*, GdkEvent*, gpointer data) {
    static_cast<HatchWindow*>(data)->RequestClose("closed");
    return TRUE;
  }

  static void TitleChanged(GObject* object, GParamSpec*, gpointer data) {
    auto* self = static_cast<HatchWindow*>(data);
    if (self->closing_ || !self->window_) return;
    const char* title = webkit_web_view_get_title(WEBKIT_WEB_VIEW(object));
    if (title && *title && g_utf8_validate(title, -1, nullptr)) {
      gtk_window_set_title(GTK_WINDOW(self->window_), title);
    }
  }

  static gboolean DecidePolicy(WebKitWebView*, WebKitPolicyDecision* decision,
                               WebKitPolicyDecisionType type, gpointer data) {
    auto* self = static_cast<HatchWindow*>(data);
    if (self->closing_ || self->submitting_ ||
        type == WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION) {
      webkit_policy_decision_ignore(decision);
      return TRUE;
    }
    if (type == WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION) {
      auto* action = webkit_navigation_policy_decision_get_navigation_action(
          WEBKIT_NAVIGATION_POLICY_DECISION(decision));
      auto* request = webkit_navigation_action_get_request(action);
      const char* url = webkit_uri_request_get_uri(request);
      if (!IsWebUrl(url) && g_strcmp0(url, "about:blank") != 0) {
        webkit_policy_decision_ignore(decision);
        return TRUE;
      }
    } else if (type == WEBKIT_POLICY_DECISION_TYPE_RESPONSE) {
      auto* response = WEBKIT_RESPONSE_POLICY_DECISION(decision);
      auto* headers = webkit_uri_response_get_http_headers(
          webkit_response_policy_decision_get_response(response));
      g_autofree char* disposition = nullptr;
      if (headers) {
        soup_message_headers_get_content_disposition(headers, &disposition,
                                                     nullptr);
      }
      if (!webkit_response_policy_decision_is_mime_type_supported(response) ||
          (disposition && g_ascii_strcasecmp(disposition, "attachment") == 0)) {
        webkit_policy_decision_ignore(decision);
        return TRUE;
      }
    }
    return FALSE;
  }

  static void LoadChanged(WebKitWebView* view, WebKitLoadEvent event,
                          gpointer data) {
    auto* self = static_cast<HatchWindow*>(data);
    if (self->closing_ || self->submitting_ || self->tls_pending_) return;
    const char* uri = webkit_web_view_get_uri(view);
    switch (event) {
      case WEBKIT_LOAD_STARTED:
        self->load_failed_ = false;
        self->UpdateUrlLabel(uri);
        break;
      case WEBKIT_LOAD_REDIRECTED:
        if (!self->initial_committed_) self->initial_redirected_ = true;
        self->UpdateUrlLabel(uri);
        break;
      case WEBKIT_LOAD_COMMITTED:
        if (!IsWebUrl(uri) && g_strcmp0(uri, "about:blank") != 0) {
          self->load_failed_ = true;
          webkit_web_view_stop_loading(view);
          return;
        }
        self->initial_committed_ = true;
        self->request_.headers.clear();
        self->UpdateUrlLabel(uri);
        break;
      case WEBKIT_LOAD_FINISHED:
        self->UpdateUrlLabel(uri);
        if (!self->load_failed_ && IsWebUrl(uri)) {
          self->ReadPageCookiesAsync(uri);
        }
        break;
    }
  }

  static gboolean LoadFailed(WebKitWebView*, WebKitLoadEvent, const gchar*,
                             GError* error, gpointer data) {
    auto* self = static_cast<HatchWindow*>(data);
    if (self->closing_ || self->submitting_ || self->tls_pending_) return TRUE;
    if (!g_error_matches(error, WEBKIT_NETWORK_ERROR,
                         WEBKIT_NETWORK_ERROR_CANCELLED) &&
        !g_error_matches(
            error, WEBKIT_POLICY_ERROR,
            WEBKIT_POLICY_ERROR_FRAME_LOAD_INTERRUPTED_BY_POLICY_CHANGE)) {
      self->load_failed_ = true;
    }
    // Suppress WebKitGTK's alternate error HTML load so a failed navigation
    // never resets load_failed_ or triggers cookie writeback on the error page.
    return TRUE;
  }

  static void OnTlsConfirmed(GObject* object, GAsyncResult* result,
                             gpointer data) {
    std::unique_ptr<PendingTlsConfirm> pending(
        static_cast<PendingTlsConfirm*>(data));
    const bool approved = ReadTlsApproval(FL_METHOD_CHANNEL(object), result);
    auto self = pending->window.lock();
    if (!self || self->closing_ || self->submitting_ || !self->view_) return;
    g_clear_object(&self->tls_cancellable_);
    self->tls_pending_ = false;
    if (!approved) return;
    auto* context = webkit_web_view_get_context(self->view_);
    if (!context) return;
    webkit_web_context_allow_tls_certificate_for_host(context, pending->cert,
                                                      pending->host.c_str());
    self->retried_tls_.emplace(pending->host, pending->cert_id);
    self->load_failed_ = false;
    if (!self->initial_committed_ && !self->initial_redirected_ &&
        pending->host == ExtractHost(self->request_.url.c_str())) {
      self->IssueInitialRequest();
    } else {
      webkit_web_view_load_uri(self->view_, pending->uri.c_str());
    }
    if (self->window_) gtk_window_present(GTK_WINDOW(self->window_));
  }

  static gboolean TlsFailed(WebKitWebView*, const gchar* uri,
                            GTlsCertificate* certificate, GTlsCertificateFlags,
                            gpointer data) {
    auto* self = static_cast<HatchWindow*>(data);
    if (self->closing_ || self->submitting_ || self->tls_pending_) return TRUE;
    self->load_failed_ = true;
    const std::string host = ExtractHost(uri);
    if (host.empty() || !certificate) return TRUE;
    const std::string cert_id = CertificateIdentity(certificate);
    if (self->retried_tls_.size() >= kMaxTlsRetries ||
        self->retried_tls_.count({host, cert_id}) > 0) {
      return TRUE;
    }
    self->tls_pending_ = true;
    self->tls_cancellable_ = g_cancellable_new();
    g_autoptr(FlValue) args = fl_value_new_map();
    fl_value_set_string_take(args, "id", fl_value_new_int(self->id_));
    fl_value_set_string_take(args, "host", fl_value_new_string(host.c_str()));
    fl_method_channel_invoke_method(
        self->channel_, "confirmHatchTls", args, self->tls_cancellable_,
        OnTlsConfirmed,
        new PendingTlsConfirm(self->shared_from_this(), uri, host, cert_id,
                              certificate));
    return TRUE;
  }

  static void ProcessEnded(WebKitWebView*, WebKitWebProcessTerminationReason,
                           gpointer data) {
    static_cast<HatchWindow*>(data)->RequestClose("cancelled");
  }

  static void OnPageCookiesRead(GObject* object, GAsyncResult* result,
                                gpointer data) {
    std::unique_ptr<PendingPageCookies> pending(
        static_cast<PendingPageCookies*>(data));
    g_autoptr(GError) error = nullptr;
    GList* cookies = webkit_cookie_manager_get_cookies_finish(
        WEBKIT_COOKIE_MANAGER(object), result, &error);
    auto self = pending->window.lock();
    if (!self || self->closing_ || self->submitting_) {
      FreeSoupCookies(cookies);
      return;
    }
    if (self->cookie_cancellable_ == pending->cancellable) {
      g_clear_object(&self->cookie_cancellable_);
    } else {
      FreeSoupCookies(cookies);
      return;
    }
    if (error) {
      FreeSoupCookies(cookies);
      return;
    }
    const std::string serialized = SerializeCookies(cookies);
    FreeSoupCookies(cookies);
    g_autoptr(FlValue) payload = fl_value_new_map();
    fl_value_set_string_take(payload, "id", fl_value_new_int(self->id_));
    fl_value_set_string_take(payload, "url",
                             fl_value_new_string(pending->url.c_str()));
    fl_value_set_string_take(payload, "cookies",
                             fl_value_new_string(serialized.c_str()));
    fl_method_channel_invoke_method(self->channel_, "hatchPageCookies", payload,
                                    nullptr, nullptr, nullptr);
  }

  static void OnSubmitEvaluated(GObject* object, GAsyncResult* result,
                                gpointer data) {
    std::unique_ptr<PendingSubmitEval> pending(
        static_cast<PendingSubmitEval*>(data));
    g_autoptr(JSCValue) value = webkit_web_view_evaluate_javascript_finish(
        WEBKIT_WEB_VIEW(object), result, nullptr);
    auto self = pending->window.lock();
    if (!self || self->closing_) return;
    g_clear_object(&self->eval_cancellable_);
    std::string html;
    g_autoptr(GBytes) body = EncodeEvaluationBody(value);
    if (body) {
      gsize length = 0;
      const auto* raw =
          static_cast<const char*>(g_bytes_get_data(body, &length));
      if (raw && length <= kMaxTextBytes) {
        std::string cleaned;
        cleaned.reserve(length);
        for (gsize i = 0; i < length; ++i) {
          if (raw[i] != '\0') cleaned.push_back(raw[i]);
        }
        g_autofree char* valid = g_utf8_make_valid(
            cleaned.data(), static_cast<gssize>(cleaned.size()));
        if (valid) html = valid;
      }
    }
    self->FinishSubmitWithCookies(pending->url, std::move(html));
  }

  static void OnSubmitCookiesRead(GObject* object, GAsyncResult* result,
                                  gpointer data) {
    std::unique_ptr<PendingSubmitCookies> pending(
        static_cast<PendingSubmitCookies*>(data));
    g_autoptr(GError) error = nullptr;
    GList* cookies = webkit_cookie_manager_get_cookies_finish(
        WEBKIT_COOKIE_MANAGER(object), result, &error);
    auto self = pending->window.lock();
    if (!self || self->closing_) {
      FreeSoupCookies(cookies);
      return;
    }
    g_clear_object(&self->cookie_cancellable_);
    if (error) {
      FreeSoupCookies(cookies);
      self->SendCompletion("answered", &pending->html, nullptr, nullptr);
      self->ScheduleDestroy();
      return;
    }
    const std::string serialized = SerializeCookies(cookies);
    FreeSoupCookies(cookies);
    self->SendCompletion("answered", &pending->html, &pending->url,
                         &serialized);
    self->ScheduleDestroy();
  }

  HatchWindows& windows_;
  FlMethodChannel* channel_;
  const int64_t id_;
  HatchRequest request_;
  GtkWidget* window_ = nullptr;
  GtkWidget* url_label_ = nullptr;
  GtkWidget* done_button_ = nullptr;
  GtkWidget* close_button_ = nullptr;
  WebKitWebView* view_ = nullptr;
  FlMethodCall* open_call_ = nullptr;
  bool durable_ = false;
  bool initial_committed_ = false;
  bool initial_redirected_ = false;
  bool load_failed_ = false;
  bool tls_pending_ = false;
  bool submitting_ = false;
  bool closing_ = false;
  bool completion_sent_ = false;
  GCancellable* eval_cancellable_ = nullptr;
  GCancellable* cookie_cancellable_ = nullptr;
  GCancellable* tls_cancellable_ = nullptr;
  guint finish_timer_ = 0;
  std::set<std::pair<std::string, std::string>> retried_tls_;
};

class WebViewProfiles {
 public:
  void AddChannel(Operations* operations) { channels_.insert(operations); }
  void RemoveChannel(Operations* operations) { channels_.erase(operations); }
  void AddHatchChannel(HatchWindows* windows) {
    hatch_channels_.insert(windows);
  }
  void RemoveHatchChannel(HatchWindows* windows) {
    hatch_channels_.erase(windows);
  }

  bool IsRetired(const Partition& partition) const {
    auto it = contexts_.find(partition);
    return it != contexts_.end() && !it->second;
  }

  WebKitWebContext* ContextFor(const Partition& partition,
                               const std::string& installation) {
    auto it = contexts_.find(partition);
    if (it != contexts_.end()) return it->second.get();
    if (installation.empty()) {
      return contexts_
          .emplace(partition, Context(NewEphemeralContext(), g_object_unref))
          .first->second.get();
    }
    const auto directory = OpenWebKitProfileDirectory(
        installation, partition.first, partition.second);
    if (directory.empty()) return nullptr;
    durable_.insert(partition);
    return contexts_
        .emplace(partition, Context(NewPersistentContext(directory),
                                    g_object_unref))
        .first->second.get();
  }

  void RevokeDurability() {
    for (auto* operations : channels_) {
      for (auto op = operations->begin(); op != operations->end();) {
        if (op->second->durable()) {
          op->second->Cancel();
          op = operations->erase(op);
        } else {
          ++op;
        }
      }
    }
    for (auto* windows : hatch_channels_) {
      for (auto win = windows->begin(); win != windows->end();) {
        if (win->second->durable()) {
          win->second->CancelForProfileChange();
          win = windows->erase(win);
        } else {
          ++win;
        }
      }
    }
    for (const auto& partition : durable_) {
      const auto it = contexts_.find(partition);
      if (it != contexts_.end() && it->second &&
          !webkit_web_context_is_ephemeral(it->second.get())) {
        contexts_.erase(it);
      }
    }
    // Keep the set: releasing contexts does not prove writer exit.
  }

  bool FencePriorRetirement(const Partition& partition) {
    // Reclamation must never target a partition reached by a writer from this
    // launch. Current-run retirements already have a fence and wait for restart.
    if (durable_.count(partition)) return false;
    for (auto* operations : channels_) {
      for (const auto& [id, operation] : *operations) {
        if (operation->partition() == partition) return false;
      }
    }
    for (auto* windows : hatch_channels_) {
      for (const auto& [id, window] : *windows) {
        if (window->partition() == partition) return false;
      }
    }
    return contexts_.emplace(partition, Context(nullptr, g_object_unref)).second;
  }

  void Retire(const Partition& partition) {
    // Leave a fence before cancelling anything, including pending creates
    // that have not obtained a storage decision or created a context yet.
    auto it = contexts_.try_emplace(partition, nullptr, g_object_unref).first;
    auto context = std::move(it->second);
    for (auto* operations : channels_) {
      for (auto op = operations->begin(); op != operations->end();) {
        if (op->second->partition() == partition) {
          op->second->Cancel();
          op = operations->erase(op);
        } else {
          ++op;
        }
      }
    }
    for (auto* windows : hatch_channels_) {
      for (auto win = windows->begin(); win != windows->end();) {
        if (win->second->partition() == partition) {
          win->second->CancelForProfileChange();
          win = windows->erase(win);
        } else {
          ++win;
        }
      }
    }
  }

 private:
  using Context = std::unique_ptr<WebKitWebContext, decltype(&g_object_unref)>;
  std::map<Partition, Context> contexts_;
  std::set<Partition> durable_;
  std::set<Operations*> channels_;
  std::set<HatchWindows*> hatch_channels_;
};

WebViewProfiles& ApplicationProfiles(GObject* app) {
  auto* profiles =
      static_cast<WebViewProfiles*>(g_object_get_data(app, kWebViewProfiles));
  if (!profiles) {
    profiles = new WebViewProfiles();
    g_object_set_data_full(app, kWebViewProfiles, profiles, [](gpointer data) {
      delete static_cast<WebViewProfiles*>(data);
    });
  }
  return *profiles;
}

struct Reclamation {
  explicit Reclamation(FlMethodCall* call)
      : call(FL_METHOD_CALL(g_object_ref(call))) {}

  void Finish(bool cancelled = false) {
    auto* reply = std::exchange(call, nullptr);
    if (!reply) return;
    if (cancelled) {
      fl_method_call_respond_error(reply, "cancelled", "Linux WebView app closed",
                                   nullptr, nullptr);
    } else {
      g_autoptr(FlValue) ids = fl_value_new_list();
      for (const auto& id : removed) {
        fl_value_append_take(ids, fl_value_new_string(id.c_str()));
      }
      fl_method_call_respond_success(reply, ids, nullptr);
    }
    g_object_unref(reply);
  }

  FlMethodCall* call;
  std::vector<Partition> targets;
  std::vector<std::string> removed;
};

struct Channel {
  Channel(GtkApplication* application, GtkWindow* window,
          FlBinaryMessenger* messenger, FlMethodChannel* channel,
          FlMethodChannel* hatch_channel)
      : messenger(messenger), channel(channel), hatch_channel(hatch_channel) {
    g_weak_ref_init(&app, G_OBJECT(application));
    g_weak_ref_init(&main_window, G_OBJECT(window));
    auto& profiles = ApplicationProfiles(G_OBJECT(application));
    profiles.AddChannel(&operations);
    profiles.AddHatchChannel(&hatch_windows);
  }

  ~Channel() {
    Close();
    g_weak_ref_clear(&app);
    g_weak_ref_clear(&main_window);
    g_object_unref(channel);
    g_object_unref(hatch_channel);
  }

  void Close() {
    if (!messenger) return;
    auto* active_messenger = std::exchange(messenger, nullptr);
    // A null method handler leaves later binary messages unanswered.
    fl_binary_messenger_set_message_handler_on_channel(
        active_messenger, kChannel, nullptr, nullptr, nullptr);
    fl_binary_messenger_set_message_handler_on_channel(
        active_messenger, kHatchChannel, nullptr, nullptr, nullptr);
    g_autoptr(GObject) application = G_OBJECT(g_weak_ref_get(&app));
    if (application) {
      auto& profiles = ApplicationProfiles(application);
      profiles.RemoveChannel(&operations);
      profiles.RemoveHatchChannel(&hatch_windows);
    }
    for (const auto& operation : operations) operation.second->Cancel();
    operations.clear();
    for (const auto& hatch : hatch_windows) hatch.second->CancelByDart();
    hatch_windows.clear();
    if (reclamation) reclamation->Finish(true);
  }

  GWeakRef app;
  GWeakRef main_window;
  FlBinaryMessenger* messenger;  // Kept alive by channel.
  FlMethodChannel* channel;
  FlMethodChannel* hatch_channel;
  Operations operations;
  HatchWindows hatch_windows;
  std::shared_ptr<Reclamation> reclamation;
};

void HandleCall(FlMethodChannel*, FlMethodCall* call, gpointer data) {
  auto* owner = static_cast<Channel*>(data);
  auto& operations = owner->operations;
  const char* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  g_autoptr(GObject) app = G_OBJECT(g_weak_ref_get(&owner->app));
  if (!app) {
    fl_method_call_respond_error(call, "cancelled", "Linux WebView app closed",
                                 nullptr, nullptr);
    return;
  }
  if (strcmp(method, "checkAvailability") == 0) {
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }
  auto& profiles = ApplicationProfiles(app);
  if (strcmp(method, "reclaimProfiles") == 0) {
    if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_LIST ||
        (owner->reclamation && owner->reclamation->call)) {
      fl_method_call_respond_error(call, "invalidRequest",
                                   "Invalid Linux WebView profile reclamation",
                                   nullptr, nullptr);
      return;
    }
    std::vector<Partition> retired;
    for (size_t i = 0; i < fl_value_get_length(args); ++i) {
      Partition partition;
      if (!ReadPartition(fl_value_get_list_value(args, i), &partition)) {
        fl_method_call_respond_error(call, "invalidRequest",
                                     "Invalid Linux WebView partition", nullptr,
                                     nullptr);
        return;
      }
      retired.push_back(std::move(partition));
    }
    auto cleanup = owner->reclamation = std::make_shared<Reclamation>(call);
    for (auto& partition : retired) {
      if (profiles.FencePriorRetirement(partition)) {
        cleanup->targets.push_back(std::move(partition));
      }
    }
    if (cleanup->targets.empty()) {
      cleanup->Finish();
    } else {
      WithWorkspaceWebKitStorage(
          GTK_APPLICATION(app),
          [cleanup, application = app](const std::string& installation) {
            if (installation.empty()) {
              ApplicationProfiles(application).RevokeDurability();
            }
            cleanup->Finish();
          },
          [cleanup](const std::string& installation) {
            for (const auto& [space, profile] : cleanup->targets) {
              if (ReclaimWebKitProfileDirectory(installation, space, profile)) {
                cleanup->removed.push_back(profile);
              }
            }
          });
    }
    return;
  }
  if (strcmp(method, "retireProfile") == 0) {
    Partition partition;
    if (!ReadPartition(args, &partition)) {
      fl_method_call_respond_error(call, "invalidRequest",
                                   "Invalid Linux WebView partition", nullptr,
                                   nullptr);
      return;
    }
    profiles.Retire(partition);
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }
  const bool create = strcmp(method, "create") == 0;
  const bool load = strcmp(method, "load") == 0;
  if (!create && !load && strcmp(method, "cancel") != 0) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  FlValue* key = args;
  if (create) {
    key = args && fl_value_get_type(args) == FL_VALUE_TYPE_MAP
              ? fl_value_lookup_string(args, "id")
              : nullptr;
  }
  if (!key || fl_value_get_type(key) != FL_VALUE_TYPE_INT ||
      fl_value_get_int(key) <= 0) {
    fl_method_call_respond_error(call, "invalidRequest",
                                 "Invalid Linux WebView operation ID", nullptr,
                                 nullptr);
    return;
  }
  int64_t id = fl_value_get_int(key);
  auto found = operations.find(id);
  if (create) {
    Request request;
    FlValue* partition = fl_value_lookup_string(args, "partition");
    if (partition && !ReadPartition(partition, &request.partition)) {
      fl_method_call_respond_error(call, "invalidRequest",
                                   "Invalid Linux WebView partition", nullptr,
                                   nullptr);
      return;
    }
    if (partition && profiles.IsRetired(request.partition)) {
      fl_method_call_respond_error(call, "cancelled",
                                   "Linux WebView partition retired", nullptr,
                                   nullptr);
      return;
    }
    const char* error = found != operations.end()
                            ? "Duplicate Linux WebView operation ID"
                            : ReadRequest(args, &request);
    if (error) {
      fl_method_call_respond_error(call, "invalidRequest", error, nullptr,
                                   nullptr);
      return;
    }
    auto operation = std::make_shared<Operation>(operations, owner->channel, id,
                                                 std::move(request));
    const auto sniffer_error = operation->PrepareSniffer();
    if (sniffer_error.code) {
      fl_method_call_respond_error(call, sniffer_error.code,
                                   sniffer_error.message, nullptr, nullptr);
      return;
    }
    operations.emplace(id, operation);
    if (!partition) {
      g_autoptr(WebKitWebContext) detached = NewEphemeralContext();
      operation->Create(detached);
      fl_method_call_respond_success(call, nullptr, nullptr);
      return;
    }
    operation->AwaitCreation(call);
    WithWorkspaceWebKitStorage(
        GTK_APPLICATION(app),
        [application = app, weak = std::weak_ptr<Operation>(operation)](
            const std::string& installation) {
          auto& profiles = ApplicationProfiles(application);
          if (installation.empty()) profiles.RevokeDurability();
          if (auto op = weak.lock()) {
            auto* context = profiles.ContextFor(op->partition(), installation);
            op->CompleteCreation(context);
          }
        });
  } else if (load) {
    if (found != operations.end()) {
      auto& operation = found->second;
      if (operation->durable()) {
        if (operation->AwaitLoad(call)) {
          WithWorkspaceWebKitStorage(
              GTK_APPLICATION(app),
              [application = app, weak = std::weak_ptr<Operation>(operation)](
                  const std::string& installation) {
                if (installation.empty()) {
                  ApplicationProfiles(application).RevokeDurability();
                } else if (auto op = weak.lock()) {
                  op->BeginLoad();
                }
              });
          return;
        }
      } else if (operation->Load(call)) {
        return;
      }
    }
    fl_method_call_respond_error(
        call, "cancelled", "Linux WebView operation is not available for loading",
        nullptr, nullptr);
  } else {
    if (found != operations.end()) {
      found->second->Cancel();
      operations.erase(found);
    }
    fl_method_call_respond_success(call, nullptr, nullptr);
  }
}

void HandleHatchCall(FlMethodChannel*, FlMethodCall* call, gpointer data) {
  auto* owner = static_cast<Channel*>(data);
  auto& windows = owner->hatch_windows;
  const char* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  g_autoptr(GObject) app = G_OBJECT(g_weak_ref_get(&owner->app));
  if (!app) {
    fl_method_call_respond_error(call, "cancelled", "Linux hatch app closed",
                                 nullptr, nullptr);
    return;
  }
  if (strcmp(method, "checkAvailability") == 0) {
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }
  if (strcmp(method, "presentMainWindow") == 0) {
    g_autoptr(GObject) main_win = G_OBJECT(g_weak_ref_get(&owner->main_window));
    if (main_win) gtk_window_present(GTK_WINDOW(main_win));
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }
  const bool open = strcmp(method, "openHatch") == 0;
  const bool submit = strcmp(method, "submitHatch") == 0;
  const bool close = strcmp(method, "closeHatch") == 0;
  if (!open && !submit && !close) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  FlValue* key = args;
  if (open) {
    key = args && fl_value_get_type(args) == FL_VALUE_TYPE_MAP
              ? fl_value_lookup_string(args, "id")
              : nullptr;
  }
  if (!key || fl_value_get_type(key) != FL_VALUE_TYPE_INT ||
      fl_value_get_int(key) <= 0) {
    fl_method_call_respond_error(call, "invalidRequest",
                                 "Invalid Linux hatch window ID", nullptr,
                                 nullptr);
    return;
  }
  const int64_t id = fl_value_get_int(key);
  auto found = windows.find(id);
  if (open) {
    auto& profiles = ApplicationProfiles(app);
    HatchRequest request;
    FlValue* partition = fl_value_lookup_string(args, "partition");
    if (partition && !ReadPartition(partition, &request.partition)) {
      fl_method_call_respond_error(call, "invalidRequest",
                                   "Invalid Linux WebView partition", nullptr,
                                   nullptr);
      return;
    }
    if (partition && profiles.IsRetired(request.partition)) {
      fl_method_call_respond_error(call, "cancelled",
                                   "Linux WebView partition retired", nullptr,
                                   nullptr);
      return;
    }
    const char* error = found != windows.end()
                            ? "Duplicate Linux hatch window ID"
                            : ReadHatchRequest(args, &request);
    if (error) {
      fl_method_call_respond_error(call, "invalidRequest", error, nullptr,
                                   nullptr);
      return;
    }
    auto hatch = std::make_shared<HatchWindow>(windows, owner->hatch_channel,
                                               id, std::move(request));
    windows.emplace(id, hatch);
    if (!partition) {
      g_autoptr(WebKitWebContext) detached = NewEphemeralContext();
      hatch->CreateAndShow(detached);
      fl_method_call_respond_success(call, nullptr, nullptr);
      return;
    }
    hatch->AwaitOpen(call);
    WithWorkspaceWebKitStorage(
        GTK_APPLICATION(app),
        [application = app, weak = std::weak_ptr<HatchWindow>(hatch)](
            const std::string& installation) {
          auto& profiles = ApplicationProfiles(application);
          if (installation.empty()) profiles.RevokeDurability();
          if (auto win = weak.lock()) {
            auto* context = profiles.ContextFor(win->partition(), installation);
            win->CompleteOpen(context);
          }
        });
  } else if (submit) {
    if (found != windows.end()) {
      found->second->Submit();
      fl_method_call_respond_success(call, nullptr, nullptr);
    } else {
      fl_method_call_respond_error(call, "cancelled",
                                   "Linux hatch window is already closed",
                                   nullptr, nullptr);
    }
  } else {
    if (found != windows.end()) {
      found->second->CancelByDart();
      windows.erase(found);
    }
    fl_method_call_respond_success(call, nullptr, nullptr);
  }
}

void CloseChannel(GtkWidget*, gpointer data) {
  static_cast<Channel*>(data)->Close();
}

}  // namespace

void RegisterBookSourceWebViewChannel(GtkApplication* app, GtkWindow* window,
                                      FlBinaryMessenger* messenger) {
  g_autoptr(FlStandardMessageCodec) messages = FL_STANDARD_MESSAGE_CODEC(
      g_object_new(partition_message_codec_get_type(), nullptr));
  g_autoptr(FlStandardMethodCodec) codec =
      fl_standard_method_codec_new_with_message_codec(messages);
  auto* owner = new Channel(
      app, window, messenger,
      fl_method_channel_new(messenger, kChannel, FL_METHOD_CODEC(codec)),
      fl_method_channel_new(messenger, kHatchChannel, FL_METHOD_CODEC(codec)));
  fl_method_channel_set_method_call_handler(owner->channel, HandleCall, owner,
                                            nullptr);
  fl_method_channel_set_method_call_handler(owner->hatch_channel,
                                            HandleHatchCall, owner, nullptr);
  g_signal_connect_data(
      window, "destroy", G_CALLBACK(CloseChannel), owner,
      [](gpointer data, GClosure*) { delete static_cast<Channel*>(data); },
      static_cast<GConnectFlags>(0));
}
