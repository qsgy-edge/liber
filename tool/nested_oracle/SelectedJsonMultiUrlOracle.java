package io.liber.oracle.nested;

import android.app.Application;
import android.app.Instrumentation;
import android.content.Context;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.util.Base64;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.BufferedInputStream;
import java.io.ByteArrayOutputStream;
import java.io.EOFException;
import java.io.File;
import java.io.InputStream;
import java.io.OutputStream;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.lang.reflect.Proxy;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.TreeMap;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;

/** Selected Legado JSON pagination fixture, run without the installation's App lifecycle. */
public final class SelectedJsonMultiUrlOracle extends Instrumentation {
    private static final String TAG = "JsonMultiUrlOracle";
    private static final String ID = "JSON-MULTI-URL-01";
    private static final String ASSET = "json-multi-url-fixtures-selected.json";
    private static final String TARGET = "com.legado.app.debug";
    private static final String APK = "593cc00c7d588e78cc32775d85aeb4d05957c6fd56f4ba942096753e8a5283b5";
    private static final String BASELINE = "a7d37f1707a70a459ad708f4fe79341d1e42d716";
    private static final int PORT = 18779;
    private static final String ORIGIN = "http://127.0.0.1:" + PORT;
    private static final String ROOT = "liber-json-multi-url-01";
    private static final String PREFIX = "liber_json_multi_url_01_";
    private static final String HEADER = "x-liber-fixture";
    private final AtomicBoolean finished = new AtomicBoolean();
    private StateSessionOracle.ScratchContext scratch;
    private Application application;
    private String negative;

    @Override public Application newApplication(ClassLoader loader, String name, Context base)
            throws InstantiationException, IllegalAccessException, ClassNotFoundException {
        scratch = new StateSessionOracle.ScratchContext(base, ROOT, PREFIX, true, true);
        application = super.newApplication(loader, Application.class.getName(), scratch);
        return application;
    }

    @Override public boolean onException(Object object, Throwable error) {
        return (scratch != null && (scratch.handleShortcutException(object, error)
                || scratch.handleFirebaseStartupException(object, error)))
            || super.onException(object, error);
    }

    @Override public void onCreate(Bundle args) {
        super.onCreate(args);
        negative = args == null ? null : args.getString("negative");
        new Handler(Looper.getMainLooper()).post(() -> {
            new Thread(this::capture, TAG).start();
        });
        Thread watchdog = new Thread(() -> {
            try {
                Thread.sleep(90000);
                send(1, new JSONObject().put("fixtureId", ID).put("promotable", false)
                    .put("fatal", "deadline exceeded; scratch may require inspection"));
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
            } catch (Exception error) {
                Log.e(TAG, "watchdog", error);
            }
        }, TAG + "-watchdog");
        watchdog.setDaemon(true);
        watchdog.start();
    }

    private void capture() {
        JSONObject report = new JSONObject();
        JSONArray observations = new JSONArray();
        JSONObject cleanup = new JSONObject();
        Object database = null;
        Replay replay = null;
        String drop = null;
        Throwable failure = null;
        boolean healthy = false;
        long started = System.currentTimeMillis();
        File prefs = new File(getTargetContext().getApplicationInfo().dataDir, "shared_prefs");
        try {
            byte[] bytes;
            try (InputStream asset = getContext().getAssets().open(ASSET)) {
                bytes = asset.readAllBytes();
            }
            JSONObject corpus = new JSONObject(new String(bytes, StandardCharsets.UTF_8));
            JSONObject target = corpus.getJSONObject("target");
            String packageName = getTargetContext().getPackageName();
            String targetHash = NestedOracle.sha256(NestedOracle.readAll(
                new File(getTargetContext().getApplicationInfo().sourceDir)));
            String harnessHash = NestedOracle.sha256(NestedOracle.readAll(
                new File(getContext().getApplicationInfo().sourceDir)));
            if ((new String(bytes, StandardCharsets.UTF_8)).contains("\r")
                    || !ID.equals(corpus.getString("fixtureId")) || corpus.getInt("schemaVersion") != 1
                    || !TARGET.equals(packageName) || !TARGET.equals(target.getString("package"))
                    || !APK.equals(targetHash) || !APK.equals(target.getString("apkSha256"))
                    || !BASELINE.equals(corpus.getString("baselineCommit"))
                    || !ORIGIN.equals(corpus.getString("origin"))) {
                throw new IllegalStateException("unexpected target APK, fixture pin or replay origin");
            }
            String corpusHash = NestedOracle.sha256(bytes);
            report.put("schemaVersion", 1).put("fixtureId", ID).put("platform", "android")
                .put("baselineCommit", BASELINE).put("corpusSha256", corpusHash)
                .put("targetPackage", TARGET).put("targetApkSha256", targetHash)
                .put("harnessApkSha256", harnessHash).put("fingerprint", Build.FINGERPRINT)
                .put("sdk", Build.VERSION.SDK_INT).put("runId", UUID.randomUUID().toString())
                .put("startedAtMillis", started).put("pid", android.os.Process.myPid())
                .put("cases", observations);
            drop = parseDrop(corpus.getJSONArray("cases"));
            report.put("drop", nullable(drop)).put("startupContainment", scratch.shortcutReceipt());
            if (!noOwnedPreferences(prefs)) {
                throw new IllegalStateException("prefixed preference residue exists; left untouched");
            }
            scratch.bindRun(new JSONObject().put("fixtureId", ID).put("corpusVersion", 1)
                .put("corpusSha256Lf", corpusHash).put("targetPackage", TARGET)
                .put("targetApkSha256", APK).put("harnessPackage", getContext().getPackageName())
                .put("harnessApkSha256", harnessHash));
            ClassLoader loader = getTargetContext().getClassLoader();
            Context app = (Context) loader.loadClass("splitties.init.AppCtxKt")
                .getMethod("getAppCtx").invoke(null);
            if (app != application || application.getBaseContext() != scratch
                    || !app.getFilesDir().equals(scratch.getFilesDir())
                    || !app.getDatabasePath("legado.db").equals(scratch.getDatabasePath("legado.db"))) {
                throw new IllegalStateException("frozen AppCtx escaped scratch");
            }
            report.put("firebaseStartupContainment", scratch.firebaseStartupReceipt());
            String probe = "liber_json_multi_url_probe";
            android.content.SharedPreferences preferences = app.getSharedPreferences(probe, 0);
            String scopedProbe = PREFIX + probe;
            if (!scratch.ownedPreferences().contains(scopedProbe)
                    || new File(prefs, probe + ".xml").exists()
                    || new File(prefs, probe + ".xml.bak").exists()) {
                throw new IllegalStateException("scratch preference probe does not own its namespace");
            }
            if (!preferences.edit().putString("probe", ID).commit()
                    || !new File(prefs, scopedProbe + ".xml").isFile()) {
                throw new IllegalStateException("scratch preference routing failed");
            }
            report.put("preferenceProbe", new JSONObject().put("name", scopedProbe).put("verified", true))
                .put("hostInitialization", HostRuntimeInit.initialize(loader,
                    corpus.getJSONObject("hostInitialization")));
            Class<?> config = loader.loadClass("io.legado.app.help.config.AppConfig");
            int threadCount = (Integer) config.getMethod("getThreadCount")
                .invoke(config.getField("INSTANCE").get(null));
            report.put("threadCount", threadCount);
            database = loader.loadClass("io.legado.app.data.AppDatabaseKt")
                .getMethod("getAppDb").invoke(null);
            replay = new Replay();
            Stage stage = new Stage(loader);
            JSONArray cases = corpus.getJSONArray("cases");
            healthy = true;
            boolean negativeObserved = false;
            for (int i = 0; i < cases.length(); i++) {
                JSONObject fixture = cases.getJSONObject(i);
                CaseTrace trace = new CaseTrace(fixture, drop, threadCount);
                replay.begin(trace);
                Object value = JSONObject.NULL;
                Throwable stageError = null;
                try {
                    value = stage.run(fixture);
                } catch (Throwable error) {
                    stageError = error;
                    Log.e(TAG, fixture.getString("id"), error);
                }
                replay.end(trace);
                observations.put(trace.observation(value, stageError));
                Log.i(TAG, trace.id + " arrivals=" + trace.arrivals + " sends=" + trace.sends
                    + " peak=" + trace.peak + " unmatched=" + trace.unmatched + " serverErrors=" + trace.errors);
                if (trace.dropped()) {
                    negativeObserved = true;
                    healthy &= trace.negativeOk();
                } else {
                    healthy &= stageError == null && trace.positiveOk();
                }
            }
            healthy &= drop == null || negativeObserved;
        } catch (Throwable error) {
            failure = error;
            if (scratch != null) scratch.refuseWaiters(error.toString());
            Log.e(TAG, "capture", error);
        } finally {
            try {
                cleanup = clean(replay, database, prefs);
            } catch (Throwable error) {
                Log.e(TAG, "cleanup", error);
                if (failure == null) failure = error;
            }
            try {
                boolean completed = healthy && failure == null && cleanup.optBoolean("ok");
                report.put("cleanup", cleanup).put("completed", completed)
                    .put("promotable", completed && drop == null)
                    .put("fatal", failure == null ? JSONObject.NULL : describe(failure))
                    .put("finishedAtMillis", System.currentTimeMillis());
                send(completed ? -1 : 1, report);
            } catch (Exception error) {
                Log.e(TAG, "report assembly", error);
                send(1, new JSONObject());
            }
        }
    }

    private String parseDrop(JSONArray cases) throws Exception {
        if (negative == null) return null;
        if (!negative.startsWith("drop=")) throw new IllegalArgumentException("use -e negative drop=<route-id>");
        String drop = negative.substring(5);
        int occurrences = 0;
        for (int i = 0; i < cases.length(); i++) {
            occurrences += Collections.frequency(strings(cases.getJSONObject(i)
                .getJSONArray("expectedRequests")), drop);
        }
        if (occurrences != 1) throw new IllegalArgumentException("drop must identify one expected request");
        return drop;
    }

    private static boolean noOwnedPreferences(File directory) {
        if (!directory.exists()) return true;
        String[] names = directory.list((parent, name) -> name.startsWith(PREFIX));
        return names != null && names.length == 0;
    }

    private JSONObject clean(Replay replay, Object database, File prefs) throws Exception {
        boolean serverClosed = replay == null || replay.shutdown();
        if (serverClosed && database != null) database.getClass().getMethod("close").invoke(database);
        JSONArray removed = new JSONArray();
        boolean removedAll = serverClosed && scratch != null && scratch.isBound();
        boolean rootRemoved = false;
        if (removedAll) {
            Set<String> fenced = scratch.ownedPreferences();
            for (String name : fenced) removedAll &= scratch.fence(name);
            if (removedAll && fenced.equals(scratch.ownedPreferences())) {
                List<String> names = new ArrayList<>(fenced);
                Collections.sort(names);
                for (String name : names) {
                    boolean deleted = scratch.deletePreference(name);
                    removed.put(new JSONObject().put("name", name).put("ok", deleted));
                    removedAll &= deleted;
                }
                removedAll &= noOwnedPreferences(prefs);
                if (removedAll) rootRemoved = scratch.removeRoot();
            } else {
                removedAll = false;
            }
        }
        return new JSONObject().put("ok", serverClosed && removedAll && rootRemoved)
            .put("serverClosed", serverClosed).put("databaseOpened", database != null)
            .put("databaseClosed", serverClosed && database != null)
            .put("preferencesRemoved", removed).put("scratchRemoved", rootRemoved)
            .put("prefixedResidueAbsent", noOwnedPreferences(prefs));
    }

    private void send(int result, JSONObject report) {
        if (!finished.compareAndSet(false, true)) return;
        Bundle status = new Bundle();
        status.putString("stream", "JSON_MULTI_URL_ORACLE_BASE64=" + Base64.encodeToString(
            report.toString().getBytes(StandardCharsets.UTF_8), Base64.NO_WRAP) + "\n");
        finish(result, status);
    }

    private static String describe(Throwable error) {
        while (error instanceof InvocationTargetException && error.getCause() != null) {
            error = error.getCause();
        }
        return error.toString();
    }

    private static Object nullable(Object value) { return value == null ? JSONObject.NULL : value; }

    private static List<String> strings(JSONArray array) throws Exception {
        List<String> result = new ArrayList<>();
        for (int i = 0; i < array.length(); i++) result.add(array.getString(i));
        return result;
    }

    private static final class Stage {
        final Class<?> sourceClass, bookClass, chapterClass, function, resultKt;
        final Method fromJson, toc, content, runBlocking;
        final ClassLoader loader;
        final Object gson, webBook, emptyContext;

        Stage(ClassLoader loader) throws Exception {
            this.loader = loader;
            sourceClass = loader.loadClass("io.legado.app.data.entities.BookSource");
            bookClass = loader.loadClass("io.legado.app.data.entities.Book");
            chapterClass = loader.loadClass("io.legado.app.data.entities.BookChapter");
            resultKt = loader.loadClass("kotlin.ResultKt");
            Class<?> web = loader.loadClass("io.legado.app.model.webBook.WebBook");
            Class<?> continuation = loader.loadClass("kotlin.coroutines.Continuation");
            function = loader.loadClass("kotlin.jvm.functions.Function2");
            webBook = web.getField("INSTANCE").get(null);
            toc = suspendMethod(web, "getChapterListAwait", sourceClass, bookClass,
                boolean.class, boolean.class, continuation);
            content = suspendMethod(web, "getContentAwait", sourceClass, bookClass,
                chapterClass, String.class, boolean.class, continuation);
            Class<?> gsonClass = loader.loadClass("com.google.gson.Gson");
            gson = gsonClass.getConstructor().newInstance();
            fromJson = gsonClass.getMethod("fromJson", String.class, Class.class);
            emptyContext = loader.loadClass("kotlin.coroutines.EmptyCoroutineContext")
                .getField("INSTANCE").get(null);
            runBlocking = loader.loadClass("kotlinx.coroutines.BuildersKt").getMethod("runBlocking",
                loader.loadClass("kotlin.coroutines.CoroutineContext"), function);
        }

        Object run(JSONObject fixture) throws Exception {
            String id = fixture.getString("id");
            String sourceUrl = ORIGIN + "/" + id;
            String start = ORIGIN + fixture.getString("start");
            String bookUrl = sourceUrl + "/book";
            String rule = fixture.getString("nextRule");
            JSONObject source = new JSONObject().put("bookSourceName", id).put("bookSourceUrl", sourceUrl)
                .put("header", new JSONObject().put("X-Liber-Fixture", id).toString())
                .put("ruleToc", new JSONObject().put("chapterList", "$.chapters")
                    .put("chapterName", "$.title").put("chapterUrl", "$.url").put("nextTocUrl", rule))
                .put("ruleContent", new JSONObject().put("content", "$.body").put("nextContentUrl", rule));
            Object sourceObject = fromJson.invoke(gson, source.toString(), sourceClass);
            Object book = bookClass.getConstructor().newInstance();
            bookClass.getMethod("setName", String.class).invoke(book, id);
            bookClass.getMethod("setOrigin", String.class).invoke(book, sourceUrl);
            bookClass.getMethod("setBookUrl", String.class).invoke(book, bookUrl);
            bookClass.getMethod("setTocUrl", String.class).invoke(book, start);
            if ("toc".equals(fixture.getString("stage"))) {
                Object result = await(toc, sourceObject, book, false, false);
                if (result != null && result.getClass().getName().equals("kotlin.Result")) {
                    result = result.getClass().getMethod("unbox-impl").invoke(result);
                }
                resultKt.getMethod("throwOnFailure", Object.class).invoke(null, result);
                JSONArray chapters = new JSONArray();
                for (Object chapter : (List<?>) result) {
                    chapters.put(new JSONObject()
                        .put("index", chapterClass.getMethod("getIndex").invoke(chapter))
                        .put("title", chapterClass.getMethod("getTitle").invoke(chapter))
                        .put("address", chapterClass.getMethod("getUrl").invoke(chapter))
                        .put("url", chapterClass.getMethod("getAbsoluteURL").invoke(chapter)));
                }
                return new JSONObject().put("chapters", chapters);
            }
            if (!"content".equals(fixture.getString("stage"))) throw new IllegalArgumentException("unknown stage");
            Object chapter = chapterClass.getConstructor().newInstance();
            chapterClass.getMethod("setBookUrl", String.class).invoke(chapter, bookUrl);
            chapterClass.getMethod("setTitle", String.class).invoke(chapter, id);
            chapterClass.getMethod("setUrl", String.class).invoke(chapter, start);
            chapterClass.getMethod("setBaseUrl", String.class).invoke(chapter, start);
            String guard = fixture.has("nextChapterUrl") ? fixture.getString("nextChapterUrl") : null;
            return new JSONObject().put("text", (String) await(content, sourceObject, book, chapter, guard, false));
        }

        private Object await(Method entry, Object... arguments) throws Exception {
            Object block = Proxy.newProxyInstance(loader, new Class<?>[]{function}, (proxy, method, args) -> {
                if ("invoke".equals(method.getName())) {
                    Object[] withContinuation = java.util.Arrays.copyOf(arguments, arguments.length + 1);
                    withContinuation[arguments.length] = args[1];
                    try {
                        return entry.invoke(webBook, withContinuation);
                    } catch (InvocationTargetException error) {
                        throw error.getCause();
                    }
                }
                if ("toString".equals(method.getName())) return TAG;
                if ("hashCode".equals(method.getName())) return System.identityHashCode(proxy);
                if ("equals".equals(method.getName())) return proxy == args[0];
                return null;
            });
            return runBlocking.invoke(null, emptyContext, block);
        }

        private static Method suspendMethod(Class<?> owner, String name, Class<?>... parameters) {
            Method match = null;
            for (Method method : owner.getMethods()) {
                if ((method.getName().equals(name) || method.getName().startsWith(name + "-"))
                        && java.util.Arrays.equals(parameters, method.getParameterTypes())) {
                    if (match != null) throw new IllegalStateException("ambiguous " + name);
                    match = method;
                }
            }
            if (match == null) throw new IllegalStateException("missing " + name);
            return match;
        }
    }

    private static final class CaseTrace {
        final String id, drop;
        final List<String> expected, cohort, reverse, sends = new ArrayList<>(), unmatched = new ArrayList<>();
        final Set<String> cohortArrivals = new HashSet<>();
        final JSONArray routes, requests = new JSONArray();
        final List<String> arrivals = new ArrayList<>(), errors = new ArrayList<>();
        int active, peak, reverseIndex;
        boolean terminal;

        CaseTrace(JSONObject fixture, String drop, int threadCount) throws Exception {
            id = fixture.getString("id");
            expected = strings(fixture.getJSONArray("expectedRequests"));
            cohort = fixture.has("cohort") ? strings(fixture.getJSONArray("cohort")) : Collections.emptyList();
            if (cohort.size() > threadCount) throw new IllegalStateException("frozen cohort exceeds measured threadCount");
            reverse = new ArrayList<>(cohort);
            Collections.reverse(reverse);
            this.drop = expected.contains(drop) ? drop : null;
            routes = fixture.getJSONArray("routes");
        }

        void reply(Socket socket) throws Exception {
            synchronized (this) {
                if (terminal) throw new IllegalStateException("request entered a sealed case");
            }
            BufferedInputStream in = new BufferedInputStream(socket.getInputStream());
            String[] first = line(in).split(" ", 3);
            if (first.length != 3 || !first[1].startsWith("/")) throw new IllegalStateException("invalid request line");
            Map<String, List<String>> headers = new TreeMap<>();
            for (String text = line(in); !text.isEmpty(); text = line(in)) {
                int colon = text.indexOf(':');
                if (colon < 1) throw new IllegalStateException("malformed request header");
                headers.computeIfAbsent(text.substring(0, colon).toLowerCase(Locale.ROOT), ignored -> new ArrayList<>())
                    .add(text.substring(colon + 1).trim());
            }
            List<String> lengths = headers.getOrDefault("content-length", Collections.singletonList("0"));
            int length = Integer.parseInt(lengths.get(0));
            if (length < 0 || length > 65536 || lengths.size() != 1 || headers.containsKey("transfer-encoding")) {
                throw new IllegalStateException("unsupported request framing");
            }
            byte[] data = new byte[length];
            for (int offset = 0; offset < length;) {
                int read = in.read(data, offset, length - offset);
                if (read < 0) throw new EOFException("request body was truncated");
                offset += read;
            }
            String body = new String(data, StandardCharsets.UTF_8);
            JSONObject route = null;
            if (Collections.singletonList(id).equals(headers.get(HEADER))) {
                for (int i = 0; i < routes.length(); i++) {
                    JSONObject candidate = routes.getJSONObject(i);
                    if (candidate.getString("path").equals(first[1])
                            && candidate.optString("method", "GET").equals(first[0])
                            && candidate.optString("body", "").equals(body)) {
                        if (route != null) throw new IllegalStateException("ambiguous replay route");
                        route = candidate;
                    }
                }
            }
            String routeId = route == null ? first[1] : route.getString("id");
            boolean dropped = routeId.equals(drop);
            int status = route == null || dropped ? 404 : 200;
            boolean batch;
            synchronized (this) {
                batch = cohort.contains(routeId) && arrivals.size() != 0;
                if (status != 200) unmatched.add(routeId);
                arrivals.add(routeId);
                requests.put(new JSONObject().put("id", routeId).put("method", first[0])
                    .put("path", first[1]).put("body", body).put("status", status)
                    .put("headers", new JSONObject(headers)));
                active++;
                peak = Math.max(peak, active);
            }
            boolean flushed = false;
            try {
                if (batch) {
                    awaitTurn(routeId);
                    Thread.sleep(35);
                }
                byte[] response = (status == 200 ? route.getJSONObject("response").toString() : "{}")
                    .getBytes(StandardCharsets.UTF_8);
                OutputStream out = socket.getOutputStream();
                String header = "HTTP/1.1 " + (status == 200 ? "200 OK" : "404 Not Found")
                    + "\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: " + response.length
                    + "\r\nConnection: close\r\n\r\n";
                synchronized (this) {
                    out.write(header.getBytes(StandardCharsets.US_ASCII));
                    out.write(response);
                    out.flush();
                    sends.add(routeId);
                    if (batch) reverseIndex++;
                    active--;
                    flushed = true;
                    notifyAll();
                }
            } finally {
                if (!flushed) {
                    synchronized (this) {
                        active--;
                        notifyAll();
                    }
                }
            }
        }

        private synchronized void awaitTurn(String route) throws Exception {
            if (!cohortArrivals.add(route)) throw new IllegalStateException("unexpected duplicate cohort arrival: " + route);
            notifyAll();
            long deadline = android.os.SystemClock.elapsedRealtime() + 4500;
            while (cohortArrivals.size() != reverse.size() || reverseIndex >= reverse.size()
                    || !route.equals(reverse.get(reverseIndex))) {
                long left = deadline - android.os.SystemClock.elapsedRealtime();
                if (left <= 0) throw new IllegalStateException("cohort barrier timed out: " + route);
                wait(left);
            }
        }

        synchronized boolean positiveOk() {
            if (!terminal || !errors.isEmpty() || !unmatched.isEmpty()) return false;
            if (cohort.isEmpty()) return expected.equals(arrivals) && expected.equals(sends) && peak == 1;
            List<String> expectedSends = new ArrayList<>();
            expectedSends.add(expected.get(0));
            expectedSends.addAll(reverse);
            List<String> actualTail = new ArrayList<>(arrivals.subList(Math.min(1, arrivals.size()), arrivals.size()));
            List<String> expectedTail = new ArrayList<>(cohort);
            Collections.sort(actualTail);
            Collections.sort(expectedTail);
            return expectedSends.equals(sends) && peak == cohort.size() && actualTail.equals(expectedTail)
                && expected.get(0).equals(arrivals.get(0));
        }

        boolean dropped() { return drop != null; }
        synchronized boolean negativeOk() {
            if (!terminal || !errors.isEmpty() || !unmatched.equals(Collections.singletonList(drop))) {
                return false;
            }
            if (cohort.isEmpty()) {
                List<String> prefix = expected.subList(0, expected.indexOf(drop) + 1);
                return prefix.equals(arrivals) && prefix.equals(sends) && peak == 1;
            }
            if (expected.get(0).equals(drop)) {
                return arrivals.equals(Collections.singletonList(drop))
                    && sends.equals(arrivals) && peak == 1;
            }
            List<String> tail = new ArrayList<>(arrivals.subList(1, arrivals.size()));
            List<String> sorted = new ArrayList<>(cohort);
            Collections.sort(tail);
            Collections.sort(sorted);
            List<String> sendOrder = new ArrayList<>();
            sendOrder.add(expected.get(0));
            sendOrder.addAll(reverse);
            return arrivals.get(0).equals(expected.get(0)) && tail.equals(sorted)
                && sendOrder.equals(sends) && peak == cohort.size();
        }

        synchronized JSONObject observation(Object value, Throwable error) throws Exception {
            return new JSONObject().put("id", id).put("outcome", error == null ? "ok" : "failure")
                .put("value", value).put("category", error == null ? JSONObject.NULL : "stage-error")
                .put("error", error == null ? JSONObject.NULL : describe(error))
                .put("requests", requests).put("sendOrder", new JSONArray(sends)).put("inFlightPeak", peak)
                .put("unmatchedRequests", new JSONArray(unmatched)).put("terminal", terminal)
                .put("serverErrors", new JSONArray(errors));
        }
    }

    private static final class Replay {
        final ServerSocket server;
        final ExecutorService clients = Executors.newFixedThreadPool(8);
        final Thread accept;
        final Map<Socket, CaseTrace> open = new HashMap<>();
        // One lock admits sockets to the current case and seals it after drain.
        CaseTrace current;
        volatile Throwable failure;

        Replay() throws Exception {
            server = new ServerSocket(PORT, 16, InetAddress.getByName("127.0.0.1"));
            accept = new Thread(this::serve, TAG + "-accept");
            accept.start();
        }

        void begin(CaseTrace trace) {
            synchronized (open) {
                if (current != null || !open.isEmpty()) {
                    throw new IllegalStateException("previous case did not drain");
                }
                current = trace;
            }
        }

        private void serve() {
            try {
                while (!server.isClosed()) {
                    Socket socket = server.accept();
                    final CaseTrace trace;
                    synchronized (open) {
                        trace = current;
                        open.put(socket, trace);
                    }
                    clients.execute(() -> handle(socket, trace));
                }
            } catch (Exception error) {
                if (!server.isClosed()) failure = error;
            }
        }

        private void handle(Socket socket, CaseTrace trace) {
            try (Socket client = socket) {
                client.setSoTimeout(4000);
                if (trace == null) throw new IllegalStateException("request outside active case");
                trace.reply(client);
            } catch (Exception error) {
                if (trace != null) {
                    synchronized (trace) { trace.errors.add(describe(error)); }
                } else {
                    failure = error;
                }
            } finally {
                synchronized (open) {
                    open.remove(socket);
                    open.notifyAll();
                }
            }
        }

        void end(CaseTrace trace) throws Exception {
            synchronized (open) {
                if (current != trace) throw new IllegalStateException("wrong case owner at drain");
                current = null;
                long deadline = android.os.SystemClock.elapsedRealtime() + 5000;
                while (!open.isEmpty()) {
                    long left = deadline - android.os.SystemClock.elapsedRealtime();
                    if (left <= 0) throw new IllegalStateException("client workers did not finish");
                    open.wait(left);
                }
                synchronized (trace) { trace.terminal = true; }
            }
        }

        boolean shutdown() throws Exception {
            server.close();
            accept.join(3000);
            synchronized (open) {
                for (Socket socket : open.keySet()) socket.close();
            }
            clients.shutdown();
            return clients.awaitTermination(6, TimeUnit.SECONDS) && !accept.isAlive() && failure == null;
        }
    }

    private static String line(BufferedInputStream input) throws Exception {
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        for (int ch; (ch = input.read()) >= 0;) {
            if (ch == '\n') return new String(bytes.toByteArray(), StandardCharsets.US_ASCII);
            if (ch != '\r') bytes.write(ch);
            if (bytes.size() > 16384) throw new IllegalStateException("HTTP line too large");
        }
        throw new EOFException("incomplete HTTP line");
    }
}
