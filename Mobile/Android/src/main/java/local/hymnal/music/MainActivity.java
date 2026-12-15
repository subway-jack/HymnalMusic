package local.hymnal.music;

import android.app.Activity;
import android.content.ComponentName;
import android.content.Intent;
import android.content.ServiceConnection;
import android.os.Bundle;
import android.os.IBinder;
import android.webkit.JavascriptInterface;
import android.webkit.WebResourceRequest;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import org.json.JSONException;
import org.json.JSONObject;

public final class MainActivity extends Activity {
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
                data = new MediaSource(String.valueOf(id), true).score();
            } catch (Exception e) {
                data = "";
            }
            String event = "{\"type\":\"score\",\"id\":" + id + ",\"data\":\"" + data + "\"}";
            runOnUiThread(() -> send(event));
        });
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
                            if (player != null) player.report();
                            break;
                        case "play":
                            startForegroundService(new Intent(MainActivity.this, PlaybackService.class)
                                .putExtra("station", event.optString("station"))
                                .putExtra("items", event.getJSONArray("items").toString()));
                            break;
                        case "append":
                            if (player != null) player.append(event.getString("station"), event.getInt("last"), event.getJSONArray("items"));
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
