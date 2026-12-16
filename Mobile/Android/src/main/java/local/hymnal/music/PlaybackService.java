package local.hymnal.music;

import android.app.*;
import android.content.*;
import android.media.*;
import android.media.session.MediaSession;
import android.media.session.PlaybackState;
import android.net.Uri;
import android.net.ConnectivityManager;
import android.os.*;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashSet;
import java.util.function.Consumer;
import org.json.*;

public final class PlaybackService extends Service {
    private static final String CHANNEL = "playback";
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final AudioAttributes attributes = new AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build();
    private AudioManager manager;
    private AudioFocusRequest focus;
    private MediaSession session;
    private MediaPlayer player;
    private MediaPlayer upcoming;
    private boolean upcomingReady;
    private String upcomingSource = "";
    private String station = "";
    private String reason = "";
    private int failures;
    private boolean prepared, wanted, failed;
    private int index;
    private int resumePosition;
    private boolean retried;
    private final Runnable retry = this::prepare;
    private JSONArray queue = new JSONArray();
    private JSONArray ids = new JSONArray();
    private final ArrayList<JSONObject> reserve = new ArrayList<>();
    private int reserveIndex;
    private Consumer<String> observer;

    public final class LocalBinder extends Binder {
        PlaybackService service() { return PlaybackService.this; }
    }

    @Override public IBinder onBind(Intent intent) { return new LocalBinder(); }

    private final BroadcastReceiver noisy = new BroadcastReceiver() {
        public void onReceive(Context context, Intent intent) { pause(); }
    };

    @Override public void onCreate() {
        super.onCreate();
        getSystemService(NotificationManager.class).createNotificationChannel(
            new NotificationChannel(CHANNEL, "播放控制", NotificationManager.IMPORTANCE_LOW));
        manager = getSystemService(AudioManager.class);
        focus = new AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
            .setAudioAttributes(attributes)
            .setOnAudioFocusChangeListener(change -> { if (change < 0) pause(); }, handler).build();
        registerReceiver(noisy, new IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY));
        session = new MediaSession(this, "HymnalMusic");
        session.setCallback(new MediaSession.Callback() {
            @Override public void onPlay() { if (!wanted) toggle(); }
            @Override public void onPause() { pause(); }
            @Override public void onSkipToNext() { step(1); }
            @Override public void onSkipToPrevious() { step(-1); }
            @Override public void onSeekTo(long position) { seek((int)position); }
            @Override public void onStop() { pause(); stopForeground(STOP_FOREGROUND_REMOVE); stopSelf(); }
        });
    }

    @Override public int onStartCommand(Intent intent, int flags, int startId) {
        try {
            discardUpcoming();
            station = intent.getStringExtra("station");
            if (station == null) station = "";
            reason = "";
            failures = 0;
            queue = new JSONArray(intent.getStringExtra("items"));
            setReserve(new JSONArray(intent.getStringExtra("reserve")));
            ids = new JSONArray();
            for (int i = 0; i < queue.length(); i++) ids.put(queue.getJSONObject(i).getInt("id"));
            index = 0;
            load();
        } catch (JSONException e) {
            stopSelf();
        }
        return START_NOT_STICKY;
    }

    private JSONObject track() { return queue.optJSONObject(index); }

    private void setReserve(JSONArray items) throws JSONException {
        reserve.clear();
        reserveIndex = 0;
        if (items == null) return;
        for (int i = 0; i < items.length(); i++) reserve.add(items.getJSONObject(i));
    }

    void append(String token, int last, JSONArray items, JSONArray background) throws JSONException {
        if (station.isEmpty() || !station.equals(token) || ids.optInt(ids.length()-1) != last) return;
        setReserve(background);
        appendTracks(items);
        report();
    }

    private void appendTracks(JSONArray items) throws JSONException {
        while (index > 8) {
            queue.remove(0);
            ids.remove(0);
            index--;
        }
        for (int i = 0; i < items.length() && ids.length() < 40; i++) {
            JSONObject item = items.getJSONObject(i);
            queue.put(item);
            ids.put(item.getInt("id"));
        }
    }

    // PlaybackService can keep running after the Activity has been destroyed.
    private void extendInBackground() throws JSONException {
        if (reserve.isEmpty()) return;
        if (reserveIndex == reserve.size()) {
            Collections.shuffle(reserve);
            reserveIndex = 0;
        }
        HashSet<String> recent = new HashSet<>();
        for (int i = Math.max(0, index - 8); i <= index; i++) recent.add(queue.getJSONObject(i).getString("src"));
        JSONArray next = new JSONArray();
        while (reserveIndex < reserve.size() && next.length() < 12) {
            JSONObject item = reserve.get(reserveIndex++);
            if (!recent.contains(item.getString("src"))) next.put(item);
        }
        if (next.length() > 0) appendTracks(next);
    }

    void endRadio() {
        station = "";
        reserve.clear();
        report();
    }

    void jump(String token, int id) {
        if (station.isEmpty() || !station.equals(token)) return;
        for (int i = index; i < ids.length(); i++) {
            if (ids.optInt(i) != id) continue;
            if (i == index) toggle();
            else advance(i - index, "skip");
            return;
        }
    }

    private void discardUpcoming() {
        if (upcoming != null) upcoming.release();
        upcoming = null;
        upcomingReady = false;
        upcomingSource = "";
    }

    private void prepareUpcoming() {
        if (!wanted || !prepared || queue.length() < 2 || !player.isPlaying()) return;
        int duration = player.getDuration();
        if (duration <= 0 || duration - resumePosition > Math.min(25000, duration / 3)) return;
        if (getSystemService(ConnectivityManager.class).isActiveNetworkMetered()) {
            discardUpcoming();
            return;
        }
        if (!upcomingSource.isEmpty() || (!station.isEmpty() && index + 1 == queue.length())) return;
        JSONObject next = queue.optJSONObject((index + 1) % queue.length());
        try {
            upcomingSource = next.getString("src");
            MediaSource media = new MediaSource(upcomingSource, false, false);
            upcoming = new MediaPlayer();
            upcoming.setAudioAttributes(attributes);
            upcoming.setWakeMode(this, PowerManager.PARTIAL_WAKE_LOCK);
            upcoming.setOnPreparedListener(item -> { if (item == upcoming) upcomingReady = true; });
            upcoming.setOnErrorListener((item, what, more) -> {
                if (upcoming == item) {
                    item.release();
                    upcoming = null;
                }
                return true;
            });
            upcoming.setDataSource(this, Uri.parse(media.url), media.headers);
            upcoming.prepareAsync();
        } catch (Exception e) {
            if (upcoming != null) upcoming.release();
            upcoming = null;
        }
    }

    private void load() {
        if (track() == null) return;
        handler.removeCallbacks(retry);
        retried = false;
        resumePosition = 0;
        wanted = true;
        prepare();
    }

    private void prepare() {
        releasePlayer();
        failed = false;
        boolean reuse = upcoming != null && upcomingSource.equals(track().optString("src"));
        boolean ready = reuse && upcomingReady;
        player = reuse ? upcoming : new MediaPlayer();
        if (reuse) upcoming = null;
        discardUpcoming();
        update();
        try {
            MediaPlayer.OnPreparedListener listener = item -> {
                if (player != item) return;
                prepared = true;
                if (resumePosition > 0) item.seekTo(resumePosition);
                if (wanted) startAudio();
                update();
            };
            player.setOnPreparedListener(listener);
            player.setOnCompletionListener(item -> {
                if (player == item && wanted) advance(1, "complete");
            });
            player.setOnErrorListener((item, what, more) -> {
                if (player != item) return true;
                retryOrFail();
                return true;
            });
            if (reuse) {
                if (ready) listener.onPrepared(player);
                return;
            }
            MediaSource media = new MediaSource(track().getString("src"), false, retried);
            player.setAudioAttributes(attributes);
            player.setWakeMode(this, PowerManager.PARTIAL_WAKE_LOCK);
            player.setDataSource(this, Uri.parse(media.url), media.headers);
            player.prepareAsync();
        } catch (Exception e) {
            retryOrFail();
        }
    }

    private void retryOrFail() {
        if (!wanted || retried) {
            fail();
            return;
        }
        retried = true;
        releasePlayer();
        update();
        handler.postDelayed(retry, 900);
    }

    private void releasePlayer() {
        prepared = false;
        if (player != null) player.release();
        player = null;
    }

    private void fail() {
        releasePlayer();
        if (!station.isEmpty() && wanted && index + 1 < queue.length() && failures++ < 3) {
            advance(1, "failure");
            return;
        }
        failed = true;
        pause();
    }

    private void startAudio() {
        wanted = manager.requestAudioFocus(focus) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED;
        if (wanted) player.start();
    }

    private void pause() {
        discardUpcoming();
        wanted = false;
        handler.removeCallbacks(retry);
        if (prepared && player.isPlaying()) player.pause();
        manager.abandonAudioFocusRequest(focus);
        update();
    }

    void toggle() {
        if (wanted) pause();
        else if (failed || player == null) {
            wanted = true;
            retried = false;
            prepare();
        }
        else if (player != null) {
            wanted = true;
            if (prepared) startAudio();
            update();
        }
    }

    void step(int delta) {
        advance(delta, delta > 0 ? "skip" : "previous");
    }

    private void advance(int delta, String cause) {
        if (queue.length() == 0) return;
        if (!station.isEmpty() && index == 0 && delta < 0) return;
        if (!station.isEmpty() && index + delta == queue.length()) {
            try { extendInBackground(); }
            catch (JSONException invalid) { reserve.clear(); }
        }
        reason = cause;
        index = Math.floorMod(index + delta, queue.length());
        load();
    }

    void seek(int ms) {
        if (!prepared) return;
        player.seekTo(Math.max(0, ms));
        update();
    }

    void observe(Consumer<String> receiver) {
        observer = receiver;
        report();
    }

    private final Runnable ticker = () -> report(false);
    void report() {
        report(true);
    }

    private void report(boolean includeQueue) {
        handler.removeCallbacks(ticker);
        if (track() == null) return;
        if (prepared) {
            resumePosition = Math.max(0, player.getCurrentPosition());
            if (resumePosition >= 10000) failures = 0;
            prepareUpcoming();
        }
        if (wanted) handler.postDelayed(ticker, 500);
        if (observer == null) return;
        try {
            JSONObject event = new JSONObject().put("id", track().getInt("id"))
                .put("station", station).put("index", index).put("reason", reason)
                .put("backing", track().getBoolean("backing")).put("playing", wanted)
                .put("loading", !prepared && !failed).put("error", failed)
                .put("position", resumePosition / 1000.0)
                .put("duration", prepared ? Math.max(0, player.getDuration()) / 1000.0 : 0);
            if (includeQueue) event.put("queue", ids).put("fromReserve", !station.isEmpty() && reserveIndex > 0);
            observer.accept(event.toString());
            reason = "";
        } catch (JSONException ignored) { }
    }

    private void update() {
        if (track() == null) return;
        int state = failed ? PlaybackState.STATE_ERROR : !wanted ? PlaybackState.STATE_PAUSED
            : prepared ? PlaybackState.STATE_PLAYING : PlaybackState.STATE_BUFFERING;
        session.setPlaybackState(new PlaybackState.Builder()
            .setActions(PlaybackState.ACTION_PLAY | PlaybackState.ACTION_PAUSE | PlaybackState.ACTION_PLAY_PAUSE
                | PlaybackState.ACTION_SKIP_TO_NEXT | PlaybackState.ACTION_SKIP_TO_PREVIOUS | PlaybackState.ACTION_SEEK_TO)
            .setState(state, prepared ? player.getCurrentPosition() : 0, prepared && wanted ? 1 : 0).build());
        String title = track().optString("title");
        String artist = track().optString("artist");
        session.setMetadata(new MediaMetadata.Builder().putString(MediaMetadata.METADATA_KEY_TITLE, title)
            .putString(MediaMetadata.METADATA_KEY_ARTIST, artist)
            .putLong(MediaMetadata.METADATA_KEY_DURATION, prepared ? player.getDuration() : 0).build());
        session.setActive(true);
        PendingIntent open = PendingIntent.getActivity(this, 0,
            new Intent(this, MainActivity.class).setFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP), PendingIntent.FLAG_IMMUTABLE);
        Notification notification = new Notification.Builder(this, CHANNEL)
            .setContentTitle(title).setContentText(artist).setContentIntent(open)
            .setSmallIcon(android.R.drawable.ic_media_play)
            .setStyle(new Notification.MediaStyle().setMediaSession(session.getSessionToken())).build();
        if (wanted) startForeground(1, notification);
        else {
            stopForeground(STOP_FOREGROUND_DETACH);
            getSystemService(NotificationManager.class).notify(1, notification);
        }
        report();
    }

    @Override public void onDestroy() {
        handler.removeCallbacksAndMessages(null);
        unregisterReceiver(noisy);
        manager.abandonAudioFocusRequest(focus);
        discardUpcoming();
        releasePlayer();
        session.release();
        getSystemService(NotificationManager.class).cancel(1);
        super.onDestroy();
    }
}
