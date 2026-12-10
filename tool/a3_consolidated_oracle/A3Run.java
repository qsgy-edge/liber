package io.liber.oracle.nested;

import android.app.Application;
import android.app.Instrumentation;
import android.content.Context;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.content.pm.Signature;
import android.os.Build;
import android.os.Bundle;
import android.os.Process;
import android.os.UserHandle;
import android.webkit.WebView;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import org.json.JSONObject;

/** The shared startup/binding boundary; never selects a corpus from arguments. */
public final class A3Run {
    private final A3Corpora corpus;
    private StateSessionOracle.ScratchContext scratch;
    private String collectorPath;
    private String collectorSha256;
    private String processStartTicks;
    private JSONObject webViewProvider;
    private JSONObject firebaseStartupContainment;

    A3Run(A3Corpora corpus) { this.corpus = corpus; }

    public String asset() { return corpus.asset; }
    public String provenanceAsset() { return corpus.provenanceAsset; }
    public String preferencePrefix() { return corpus.prefix; }
    public String fixtureId() { return corpus.fixtureId; }
    public boolean isTitleLifecycle() { return corpus == A3Corpora.READER_TITLE_LIFECYCLE; }
    public StateSessionOracle.ScratchContext scratch() { return scratch; }

    public Application newApplication(Instrumentation entry, Context target)
            throws InstantiationException, IllegalAccessException, ClassNotFoundException {
        Context harness = entry.getContext();
        if (harness == null || !A3Corpora.PACKAGE.equals(harness.getPackageName())
                || !A3Corpora.TARGET.equals(target.getPackageName())
                || !corpus.component.equals(entry.getClass().getName())
                || Build.VERSION.SDK_INT != 36 || !A3Corpora.FINGERPRINT.equals(Build.FINGERPRINT)
                || !Process.myUserHandle().equals(UserHandle.getUserHandleForUid(A3Corpora.USER_UID))) {
            throw new IllegalStateException("A3 instrumentation component, target, device or user differs");
        }
        try {
            collectorPath = harness.getApplicationInfo().sourceDir;
            String stat = new String(read(new FileInputStream("/proc/self/stat")), StandardCharsets.UTF_8);
            int end = stat.lastIndexOf(')');
            if (end < 0) throw new IllegalStateException("A3 process stat malformed");
            String[] fields = stat.substring(end + 1).trim().split("\\s+");
            if (fields.length <= 19 || !fields[19].matches("[1-9][0-9]*")) {
                throw new IllegalStateException("A3 process start time absent");
            }
            processStartTicks = fields[19];
            webViewProvider = verifyWebViewCandidate(target);
        } catch (Exception error) {
            throw new IllegalStateException("A3 pre-application identity could not be verified", error);
        }
        scratch = new StateSessionOracle.ScratchContext(target, corpus.root, corpus.prefix, true, true);
        return Instrumentation.newApplication(GuardedReaderApplication.class, scratch);
    }

    public boolean onException(Object object, Throwable error) {
        return scratch != null && (scratch.handleShortcutException(object, error)
            || scratch.handleFirebaseStartupException(object, error));
    }

    public boolean admitCorpus(Instrumentation entry, Bundle args) {
        if (args != null && corpus.key.equals(args.getString("corpus"))) return true;
        if (scratch != null) scratch.refuseWaiters("A3 corpus argument differs from the fixed component");
        Bundle status = new Bundle();
        status.putString("stream", "Wrong A3 instrumentation entry or corpus; refusing.\n");
        entry.finish(1, status);
        return false;
    }

    public byte[] readCorpus(Context harness) throws Exception {
        byte[] bytes = read(harness.getAssets().open(corpus.asset));
        if (!corpus.sha256.equals(hex(MessageDigest.getInstance("SHA-256").digest(bytes)))) {
            throw new IllegalStateException("A3 corpus asset hash differs");
        }
        return bytes;
    }

    public String collectorSha256() throws Exception {
        if (collectorSha256 == null) {
            MessageDigest sha = MessageDigest.getInstance("SHA-256");
            try (InputStream input = new FileInputStream(collectorPath)) {
                byte[] buffer = new byte[65536];
                int n;
                while ((n = input.read(buffer)) != -1) sha.update(buffer, 0, n);
            }
            collectorSha256 = hex(sha.digest());
        }
        return collectorSha256;
    }

    public JSONObject afterBind(boolean retainOwner) throws Exception {
        firebaseStartupContainment = scratch.firebaseStartupReceipt();
        if (retainOwner) {
            File owner = new File(scratch.root, "a3-owner.json");
            if (!owner.createNewFile()) throw new IllegalStateException("A3 owner already exists");
            try (FileOutputStream output = new FileOutputStream(owner)) {
                output.write(identity().toString().getBytes(StandardCharsets.UTF_8));
                output.getFD().sync();
            }
        }
        return firebaseStartupContainment;
    }

    public void decorateReport(JSONObject report) throws Exception {
        report.put("a3", identity()).put("webViewProvider", webViewProvider)
            .put("firebaseStartupContainment", firebaseStartupContainment == null
                ? JSONObject.NULL : firebaseStartupContainment);
    }

    private JSONObject identity() throws Exception {
        return new JSONObject().put("key", corpus.key).put("component", corpus.component)
            .put("pid", Process.myPid()).put("processStartTicks", processStartTicks)
            .put("collectorSha256", collectorSha256());
    }

    private static JSONObject verifyWebViewCandidate(Context target) throws Exception {
        // This query does not load WebView. Do not initialize WebView just to make a receipt.
        PackageInfo candidate = WebView.getCurrentWebViewPackage();
        requireProvider(candidate);
        PackageInfo installed = target.getPackageManager().getPackageInfo(
            candidate.packageName, PackageManager.GET_SIGNING_CERTIFICATES);
        requireProvider(installed);
        if (!candidate.applicationInfo.sourceDir.equals(installed.applicationInfo.sourceDir)
                || installed.signingInfo == null) {
            throw new IllegalStateException("A3 WebView signer lookup did not match its candidate APK");
        }
        Signature[] signers = installed.signingInfo.getApkContentsSigners();
        if (signers == null || signers.length != 1) {
            throw new IllegalStateException("A3 WebView candidate does not have exactly one signer");
        }
        String signer = hex(MessageDigest.getInstance("SHA-256").digest(signers[0].toByteArray()));
        if (!A3Corpora.WEBVIEW_SIGNER.equals(signer)) {
            throw new IllegalStateException("A3 WebView candidate signer differs");
        }
        return new JSONObject().put("package", candidate.packageName)
            .put("versionName", candidate.versionName).put("versionCode", candidate.getLongVersionCode())
            .put("signerSha256", signer);
    }

    private static void requireProvider(PackageInfo info) {
        if (info == null || !A3Corpora.WEBVIEW_PACKAGE.equals(info.packageName)
                || !A3Corpora.WEBVIEW_VERSION.equals(info.versionName)
                || A3Corpora.WEBVIEW_VERSION_CODE != info.getLongVersionCode()
                || info.applicationInfo == null || info.applicationInfo.sourceDir == null) {
            throw new IllegalStateException("A3 WebView candidate differs");
        }
    }

    private static byte[] read(InputStream input) throws Exception {
        try (InputStream in = input; ByteArrayOutputStream output = new ByteArrayOutputStream()) {
            byte[] buffer = new byte[8192];
            int n;
            while ((n = in.read(buffer)) != -1) output.write(buffer, 0, n);
            return output.toByteArray();
        }
    }

    private static String hex(byte[] bytes) {
        StringBuilder text = new StringBuilder();
        for (byte b : bytes) {
            text.append(Character.forDigit((b >> 4) & 15, 16));
            text.append(Character.forDigit(b & 15, 16));
        }
        return text.toString();
    }
}
