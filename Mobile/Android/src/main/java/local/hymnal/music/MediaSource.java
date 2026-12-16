package local.hymnal.music;

import android.util.Base64;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.Calendar;
import java.util.HashMap;
import java.util.Locale;
import java.util.Map;

final class MediaSource {
    final String url;
    final Map<String,String> headers = new HashMap<>();

    // Mirror the public request format used by Scripts/hymnal_service.py.
    MediaSource(String id, boolean image, boolean backup) {
        if (!image && id.matches("https://w247\\.net/files/songs/[^?#\\s]+\\.mp3")) {
            url = id;
            return;
        }
        if (!id.matches("[1-9][0-9]{0,9}") || Long.parseLong(id) >= Integer.MAX_VALUE) {
            throw new IllegalArgumentException("Invalid media ID");
        }
        Calendar epoch = Calendar.getInstance();
        epoch.clear();
        epoch.set(2010, Calendar.JANUARY, 1);
        long now = System.currentTimeMillis();
        long seconds = (now - epoch.getTimeInMillis()) / 1000;
        String checksum = digest(seconds + id).substring(12, 16);
        String host = backup ? "23.40012122.xyz" : "11.40012122.xyz";
        url = "https://" + host + ":9000/api/download/" + (image ? "image" : "music")
            + "?id=" + id + "&timestamp=" + seconds + "&code=" + checksum;
        headers.put("appid", "hymn");
        headers.put("timestamp", String.valueOf(now));
        headers.put("token", digest("hymnshigeben" + now));
    }

    private static String digest(String value) {
        try {
            byte[] data = MessageDigest.getInstance("MD5").digest(value.getBytes(StandardCharsets.UTF_8));
            StringBuilder result = new StringBuilder();
            for (byte b : data) result.append(String.format(Locale.ROOT, "%02x", b));
            return result.toString();
        } catch (NoSuchAlgorithmException e) {
            throw new IllegalStateException(e);
        }
    }

    static String score(int id) throws IOException {
        try {
            return new MediaSource(String.valueOf(id), true, false).downloadScore();
        } catch (IOException error) {
            if (Thread.currentThread().isInterrupted()) throw error;
            return new MediaSource(String.valueOf(id), true, true).downloadScore();
        }
    }

    private String downloadScore() throws IOException {
        HttpURLConnection request = (HttpURLConnection)new URL(url).openConnection();
        headers.forEach(request::setRequestProperty);
        request.setConnectTimeout(8000);
        request.setReadTimeout(15000);
        request.setInstanceFollowRedirects(false);
        try {
            if (request.getResponseCode() != 200) throw new IOException("Score unavailable");
            try (InputStream stream = request.getInputStream()) {
                ByteArrayOutputStream bytes = new ByteArrayOutputStream();
                byte[] block = new byte[16384];
                int count;
                while ((count = stream.read(block)) != -1) {
                    if (Thread.currentThread().isInterrupted() || bytes.size() + count > 10000000) throw new IOException();
                    bytes.write(block, 0, count);
                }
                byte[] image = bytes.toByteArray();
                if (image.length < 8) throw new IOException("Incomplete score image");
                boolean png = image[0] == (byte)0x89 && image[1] == 'P' && image[2] == 'N' && image[3] == 'G';
                boolean jpeg = image[0] == (byte)0xff && image[1] == (byte)0xd8 && image[2] == (byte)0xff;
                boolean gif = image[0] == 'G' && image[1] == 'I' && image[2] == 'F' && image[3] == '8';
                if (!png && !jpeg && !gif) throw new IOException("Invalid score image");
                return Base64.encodeToString(image, Base64.NO_WRAP);
            }
        } finally {
            request.disconnect();
        }
    }
}
