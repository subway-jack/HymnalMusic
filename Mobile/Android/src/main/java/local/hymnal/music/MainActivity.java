package local.hymnal.music;

import android.app.Activity;
import android.content.ActivityNotFoundException;
import android.content.ComponentName;
import android.content.Intent;
import android.content.ServiceConnection;
import android.net.Uri;
import android.os.Bundle;
import android.os.IBinder;
import android.webkit.JavascriptInterface;
import android.webkit.WebResourceRequest;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.Toast;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import org.json.JSONException;
import org.json.JSONObject;

public final class MainActivity extends Activity {
    private static final String RELEASE = "https://github.com/subway-jack/HymnalMusic/releases/latest";
    private WebView view;
    private PlaybackService player;
    private boolean ready;
    private final ExecutorService scores = Executors.newFixedThreadPool(2);
    private Future<?> fetch;
    private final ServiceConnection connection = new ServiceConnection() {
        public void onServiceConnected(ComponentName name, IBinder binder) {
            player = ((PlaybackService.LocalBinder)binder).service();
            player.observe(MainActivity.this::send);
        }
        public void onServiceDisconnected(ComponentName name) { player = null; }
    };

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        view = new WebView(this);
        view.getSettings().setJavaScriptEnabled(true);
        view.getSettings().setDomStorageEnabled(true);
        view.getSettings().setAllowFileAccess(false);
        view.getSettings().setAllowContentAccess(false);
        view.setWebViewClient(new WebViewClient() {
            @Override public boolean shouldOverrideUrlLoading(WebView web, WebResourceRequest request) {
                return true;
            }
        });
        view.addJavascriptInterface(new Bridge(), "Hymnal");
        setContentView(view);
        bindService(new Intent(this, PlaybackService.class), connection, BIND_AUTO_CREATE);
        view.loadUrl("file:///android_asset/index.html");
    }

    private void send(String json) {
        if (ready && !isDestroyed()) view.evaluateJavascript("window.receive(" + json + ")", null);
    }

    private void fetchScore(int id) {
        if (fetch != null) fetch.cancel(true);
        fetch = scores.submit(() -> {
            String data;
            try {
                data = MediaSource.score(id);
            } catch (Exception e) {
                data = "";
            }
            String event = "{\"type\":\"score\",\"id\":" + id + ",\"data\":\"" + data + "\"}";
            runOnUiThread(() -> send(event));
        });
    }

    private void checkUpdates() {
        scores.submit(() -> {
            HttpURLConnection connection = null;
            String latest = "";
            try {
                connection = (HttpURLConnection)new URL(RELEASE + "/download/mobile.json").openConnection();
                connection.setConnectTimeout(10000);
                connection.setReadTimeout(10000);
                connection.setUseCaches(false);
                if (connection.getResponseCode() == 200) {
                    try (InputStream input = connection.getInputStream()) {
                        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
                        byte[] chunk = new byte[1024];
                        int count;
                        while ((count = input.read(chunk)) != -1 && bytes.size() < 4096)
                            bytes.write(chunk, 0, count);
                        JSONObject feed = new JSONObject(bytes.toString("UTF-8"));
                        if (feed.getInt("schema_version") == 1) latest = feed.getString("Android");
                    }
                }
            } catch (java.io.IOException | JSONException ignored) {
                // An empty result leaves the manual retry action available.
            } finally {
                if (connection != null) connection.disconnect();
            }
            String result = latest.matches("[0-9]+\\.[0-9]+\\.[0-9]+") ? latest : "";
            runOnUiThread(() -> send("{\"type\":\"update\",\"latest\":\"" + result + "\"}"));
        });
    }

    private void openRelease(boolean download) {
        String path = download ? "/download/HymnalMusic-Android.apk" : "";
        try { startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse(RELEASE + path))); }
        catch (ActivityNotFoundException e) {
            Toast.makeText(this, "请先安装浏览器", Toast.LENGTH_SHORT).show();
        }
    }

    public final class Bridge {
        @JavascriptInterface public void postMessage(String payload) {
            runOnUiThread(() -> {
                if (isDestroyed()) return;
                try {
                    JSONObject event = new JSONObject(payload);
                    switch (event.getString("type")) {
                        case "ready":
                            ready = true;
                            send("{\"type\":\"platform\",\"platform\":\"Android\",\"version\":\"" + BuildConfig.VERSION_NAME + "\"}");
                            if (player != null) player.report();
                            break;
                        case "checkUpdates": checkUpdates(); break;
                        case "releases": openRelease(false); break;
                        case "upgrade": openRelease(true); break;
                        case "play":
                            startForegroundService(new Intent(MainActivity.this, PlaybackService.class)
                                .putExtra("station", event.optString("station"))
                                .putExtra("reserve", event.optString("reserve", "[]"))
                                .putExtra("items", event.getJSONArray("items").toString()));
                            break;
                        case "append":
                            if (player != null) player.append(event.getString("station"), event.getInt("last"),
                                event.getJSONArray("items"), event.optJSONArray("reserve"));
                            break;
                        case "endRadio": if (player != null) player.endRadio(); break;
                        case "jump":
                            if (player != null) player.jump(event.getString("station"), event.getInt("id"));
                            break;
                        case "toggle": if (player != null) player.toggle(); break;
                        case "step": if (player != null) player.step(event.getInt("delta")); break;
                        case "seek": if (player != null) player.seek((int)(1000 * event.getDouble("seconds"))); break;
                        case "score": fetchScore(event.getInt("id")); break;
                    }
                } catch (JSONException ignored) { }
            });
        }
    }

    @Override public void onBackPressed() {
        view.evaluateJavascript("window.goBack && window.goBack()", handled -> {
            if (!"true".equals(handled)) moveTaskToBack(true);
        });
    }

    @Override protected void onDestroy() {
        ready = false;
        if (player != null) player.observe(null);
        unbindService(connection);
        scores.shutdownNow();
        view.destroy();
        super.onDestroy();
    }
}
