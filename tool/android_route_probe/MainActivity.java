package com.yunxian.routeprobe;

import android.app.Activity;
import android.content.Intent;
import android.graphics.Color;
import android.net.ConnectivityManager;
import android.net.InetAddresses;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.os.Bundle;
import android.util.AtomicFile;
import android.view.Gravity;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.TextView;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.Proxy;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.Objects;
import javax.net.ssl.HttpsURLConnection;

/** Debug-only, independent application UID. Never bind the request to a specific network. */
public final class MainActivity extends Activity {
    private static final String PROBE = "com.yunxian.routeprobe.PROBE";
    private static final String AWS_CHECK = "com.yunxian.routeprobe.AWS_CHECK";
    private ConnectivityManager connectivity;
    private AtomicFile result;
    private AtomicFile outcome;
    private TextView status;
    private TextView network;
    private Button start;
    private Button awsStart;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        connectivity = getSystemService(ConnectivityManager.class);
        File cache = getCacheDir();
        if (cache == null) cache = new File(getApplicationInfo().dataDir, "cache");
        result = new AtomicFile(new File(cache, "probe.txt"));
        outcome = new AtomicFile(new File(cache, "outcome.txt"));

        LinearLayout page = new LinearLayout(this);
        page.setOrientation(LinearLayout.VERTICAL);
        page.setGravity(Gravity.CENTER);
        page.setBackgroundColor(Color.WHITE);
        status = line(page, "尚未检测", 26);
        network = line(page, "", 16);
        start = new Button(this);
        start.setText("使用 ipify 检测 IPv4 出口");
        start.setOnClickListener(v -> probe(false));
        page.addView(start);
        awsStart = new Button(this);
        awsStart.setText("使用 AWS 检测 IPv4 出口");
        awsStart.setOnClickListener(v -> probe(true));
        page.addView(awsStart);
        setContentView(page);
        if (state == null) dispatch(getIntent().getAction());
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        dispatch(intent.getAction());
    }

    private void dispatch(String action) {
        if (PROBE.equals(action)) probe(false);
        if (AWS_CHECK.equals(action)) probe(true);
    }

    @Override
    protected void onResume() {
        super.onResume();
        showNetwork();
    }

    private TextView line(LinearLayout page, String text, int size) {
        TextView view = new TextView(this);
        view.setText(text);
        view.setTextSize(size);
        view.setTextColor(Color.rgb(21, 84, 80));
        view.setGravity(Gravity.CENTER);
        view.setPadding(24, 16, 24, 16);
        page.addView(view);
        return view;
    }

    private void showNetwork() {
        Network current = connectivity.getActiveNetwork();
        NetworkCapabilities caps = current == null ? null : connectivity.getNetworkCapabilities(current);
        String kind = caps == null ? "未知" :
            (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) ? "VPN" : "非 VPN");
        network.setText("默认网络 · " + kind);
    }

    private void probe(boolean useAws) {
        if (!start.isEnabled()) return;
        outcome.delete();
        result.delete();
        start.setEnabled(false);
        awsStart.setEnabled(false);
        status.setText("检测中…");
        showNetwork();
        new Thread(() -> {
            try {
                Network before = connectivity.getActiveNetwork();
                byte[] answer = fetch(useAws);
                if (before == null || !Objects.equals(before, connectivity.getActiveNetwork())) {
                    throw new NetworkChangedException();
                }
                writeCache(result, answer);
                writeCache(outcome, "200".getBytes(StandardCharsets.US_ASCII));
                runOnUiThread(() -> finishProbe(true));
            } catch (Exception failure) {
                result.delete();
                // Never write exception messages, URLs, stack traces or response bodies to diagnostics.
                String reason = failure instanceof HttpFailure
                    ? Integer.toString(((HttpFailure) failure).code)
                    : failure.getClass().getSimpleName();
                if (!reason.matches("[1-5][0-9]{2}|[A-Za-z][A-Za-z0-9_]*")) reason = "IOException";
                try {
                    writeCache(outcome, reason.getBytes(StandardCharsets.US_ASCII));
                } catch (Exception unavailable) {
                    outcome.delete();
                }
                runOnUiThread(() -> finishProbe(false));
            }
        }, "route-probe").start();
    }

    private void finishProbe(boolean success) {
        start.setEnabled(true);
        awsStart.setEnabled(true);
        status.setText(success ? "检测成功" : "检测失败");
        showNetwork();
    }

    private static void writeCache(AtomicFile target, byte[] bytes) throws IOException {
        File parent = target.getBaseFile().getParentFile();
        if (!parent.isDirectory() && !parent.mkdirs() && !parent.isDirectory()) throw new IOException();
        FileOutputStream file = target.startWrite();
        try {
            file.write(bytes);
            file.getFD().sync();
            target.finishWrite(file);
        } catch (IOException failure) {
            target.failWrite(file);
            throw failure;
        }
        if (!Arrays.equals(bytes, target.readFully())) throw new IOException();
    }

    private static final class HttpFailure extends IOException {
        final int code;
        HttpFailure(int code) { this.code = code; }
    }

    private static final class NetworkChangedException extends IOException {}
    private static final class InvalidAddressException extends IOException {}

    private static byte[] fetch(boolean useAws) throws IOException {
        URL endpoint = new URL(useAws ? "https://checkip.amazonaws.com/" : "https://api.ipify.org/");
        HttpsURLConnection request = (HttpsURLConnection) endpoint.openConnection(Proxy.NO_PROXY);
        request.setConnectTimeout(8000);
        request.setReadTimeout(8000);
        request.setInstanceFollowRedirects(false);
        request.setUseCaches(false);
        try {
            int code = request.getResponseCode();
            if (code != 200) throw new HttpFailure(code);
            byte[] body = new byte[32];
            int size = 0;
            try (InputStream input = request.getInputStream()) {
                int next;
                while ((next = input.read()) != -1) {
                    if (size == body.length) throw new InvalidAddressException();
                    body[size++] = (byte) next;
                }
            }
            String text = new String(body, 0, size, StandardCharsets.US_ASCII).trim();
            InetAddress address = InetAddresses.parseNumericAddress(text);
            if (!(address instanceof Inet4Address) || !text.equals(address.getHostAddress()) ||
                address.isAnyLocalAddress() || address.isLoopbackAddress() || address.isLinkLocalAddress() ||
                address.isMulticastAddress() || address.isSiteLocalAddress()) throw new InvalidAddressException();
            return text.getBytes(StandardCharsets.US_ASCII);
        } finally {
            request.disconnect();
        }
    }
}
