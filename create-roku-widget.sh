#!/usr/bin/env bash
# Generates a minimal Roku remote Android project (home screen widget + Quick Settings tile)
# and a GitHub Actions workflow that builds a signed APK and publishes it as a GitHub Release.
#
# Usage: bash create-roku-widget.sh [target-dir]
set -euo pipefail

DIR="${1:-roku-remote}"
PKG_DIR="app/src/main/java/app/rokuremote"
mkdir -p "$DIR"
cd "$DIR"
mkdir -p "$PKG_DIR" app/src/main/res/{layout,xml,drawable,values} .github/workflows

# ---------------------------------------------------------------- Gradle
cat > settings.gradle <<'EOF'
pluginManagement {
    repositories { google(); mavenCentral(); gradlePluginPortal() }
}
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories { google(); mavenCentral() }
}
rootProject.name = "RokuRemote"
include ':app'
EOF

cat > build.gradle <<'EOF'
plugins {
    id 'com.android.application' version '8.5.2' apply false
}
EOF

cat > gradle.properties <<'EOF'
org.gradle.jvmargs=-Xmx2g
android.nonTransitiveRClass=true
EOF

cat > app/build.gradle <<'EOF'
plugins {
    id 'com.android.application'
}

android {
    namespace 'app.rokuremote'
    compileSdk 34

    defaultConfig {
        applicationId 'app.rokuremote'
        minSdk 24
        targetSdk 34
        versionCode 1
        versionName '1.0'
    }

    signingConfigs {
        main {
            storeFile file('../signing.jks')
            storePassword 'rokuremote'
            keyAlias 'key'
            keyPassword 'rokuremote'
        }
    }

    buildTypes {
        release {
            minifyEnabled false
            signingConfig signingConfigs.main
        }
    }

    lint {
        abortOnError false
        checkReleaseBuilds false
    }
}

// No dependencies on purpose: plain Android framework only.
EOF

cat > .gitignore <<'EOF'
.gradle/
build/
local.properties
*.iml
.idea/
EOF

# ---------------------------------------------------------------- Workflow
cat > .github/workflows/build.yml <<'EOF'
name: Build APK

on:
  push:
    branches: [main]
  workflow_dispatch:

permissions:
  contents: write

jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4

      - uses: actions/setup-java@v4
        with:
          distribution: temurin
          java-version: '17'

      - uses: gradle/actions/setup-gradle@v4
        with:
          gradle-version: '8.7'

      # First run only: create a signing key and commit it, so every later build
      # is signed the same way and installs as an in-place update.
      - name: Create signing key if missing
        run: |
          if [ ! -f signing.jks ]; then
            keytool -genkeypair -keystore signing.jks -storepass rokuremote -keypass rokuremote \
              -alias key -keyalg RSA -keysize 2048 -validity 36500 -dname "CN=Roku Remote"
            git config user.name "github-actions"
            git config user.email "github-actions@users.noreply.github.com"
            git add signing.jks
            git commit -m "Add signing key [skip ci]"
            git push
          fi

      - name: Build
        run: gradle --no-daemon assembleRelease

      - name: Rename APK
        run: cp app/build/outputs/apk/release/app-release.apk roku-remote.apk

      - uses: actions/upload-artifact@v4
        with:
          name: roku-remote
          path: roku-remote.apk

      - name: Publish release
        uses: softprops/action-gh-release@v2
        with:
          tag_name: build-${{ github.run_number }}
          name: Build ${{ github.run_number }}
          files: roku-remote.apk
EOF

# ---------------------------------------------------------------- Manifest
cat > app/src/main/AndroidManifest.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android">

    <!-- The only permission: send HTTP requests to the Roku on your LAN. -->
    <uses-permission android:name="android.permission.INTERNET" />

    <application
        android:allowBackup="false"
        android:icon="@drawable/ic_launcher"
        android:label="Roku Remote"
        android:theme="@android:style/Theme.DeviceDefault.Light"
        android:usesCleartextTraffic="true">

        <!-- Launcher screen for setting the Roku IP; also the widget's setup screen. -->
        <activity
            android:name=".MainActivity"
            android:exported="true">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
            </intent-filter>
            <intent-filter>
                <action android:name="android.appwidget.action.APPWIDGET_CONFIGURE" />
            </intent-filter>
        </activity>

        <receiver
            android:name=".RemoteWidget"
            android:exported="true">
            <intent-filter>
                <action android:name="android.appwidget.action.APPWIDGET_UPDATE" />
            </intent-filter>
            <meta-data
                android:name="android.appwidget.provider"
                android:resource="@xml/widget_info" />
        </receiver>

        <!-- Quick Settings tile: toggles power; reachable from the lock screen shade. -->
        <service
            android:name=".PowerTile"
            android:exported="true"
            android:icon="@drawable/ic_power"
            android:label="Roku Power"
            android:permission="android.permission.BIND_QUICK_SETTINGS_TILE">
            <intent-filter>
                <action android:name="android.service.quicksettings.action.QS_TILE" />
            </intent-filter>
        </service>
    </application>
</manifest>
EOF

# ---------------------------------------------------------------- Java
cat > "$PKG_DIR/Roku.java" <<'EOF'
package app.rokuremote;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.SharedPreferences;
import android.os.Handler;
import android.os.Looper;
import android.widget.Toast;

import java.net.HttpURLConnection;
import java.net.URL;

/** Sends Roku External Control Protocol (ECP) key presses: POST http://host:8060/keypress/KEY */
final class Roku {
    private Roku() {}

    static String host(Context c) {
        SharedPreferences p = c.getSharedPreferences("roku", Context.MODE_PRIVATE);
        return p.getString("host", "");
    }

    static void saveHost(Context c, String host) {
        c.getSharedPreferences("roku", Context.MODE_PRIVATE).edit().putString("host", host).apply();
    }

    /** Fire and forget. pr may be null; if set, it is finished when the request completes. */
    static void press(final Context c, final String key, final BroadcastReceiver.PendingResult pr) {
        final Context app = c.getApplicationContext();
        final String host = host(app);
        final Handler ui = new Handler(Looper.getMainLooper());
        if (host.isEmpty()) {
            toast(ui, app, "Open Roku Remote and set the Roku IP first");
            if (pr != null) pr.finish();
            return;
        }
        new Thread(new Runnable() {
            @Override public void run() {
                boolean ok = false;
                HttpURLConnection conn = null;
                try {
                    conn = (HttpURLConnection) new URL("http://" + host + ":8060/keypress/" + key).openConnection();
                    conn.setConnectTimeout(2000);
                    conn.setReadTimeout(2000);
                    conn.setRequestMethod("POST");
                    conn.setDoOutput(true);
                    conn.setFixedLengthStreamingMode(0);
                    ok = conn.getResponseCode() == 200;
                } catch (Exception ignored) {
                } finally {
                    if (conn != null) conn.disconnect();
                }
                if (!ok) toast(ui, app, "Roku not reachable");
                if (pr != null) pr.finish();
            }
        }).start();
    }

    private static void toast(Handler ui, final Context c, final String msg) {
        ui.post(new Runnable() {
            @Override public void run() { Toast.makeText(c, msg, Toast.LENGTH_SHORT).show(); }
        });
    }
}
EOF

cat > "$PKG_DIR/RemoteWidget.java" <<'EOF'
package app.rokuremote;

import android.app.PendingIntent;
import android.appwidget.AppWidgetManager;
import android.appwidget.AppWidgetProvider;
import android.content.Context;
import android.content.Intent;
import android.widget.RemoteViews;

public class RemoteWidget extends AppWidgetProvider {
    static final String ACTION = "app.rokuremote.KEY";

    // Button ids and the Roku ECP key each one sends (same order).
    private static final int[] IDS = {
            R.id.k_power, R.id.k_home, R.id.k_back, R.id.k_info,
            R.id.k_up, R.id.k_left, R.id.k_select, R.id.k_right, R.id.k_down,
            R.id.k_rev, R.id.k_play, R.id.k_fwd, R.id.k_replay,
            R.id.k_mute, R.id.k_voldown, R.id.k_volup
    };
    private static final String[] KEYS = {
            "Power", "Home", "Back", "Info",
            "Up", "Left", "Select", "Right", "Down",
            "Rev", "Play", "Fwd", "InstantReplay",
            "VolumeMute", "VolumeDown", "VolumeUp"
    };

    static void render(Context ctx, AppWidgetManager mgr, int[] widgetIds) {
        RemoteViews rv = new RemoteViews(ctx.getPackageName(), R.layout.widget);
        for (int i = 0; i < IDS.length; i++) {
            Intent in = new Intent(ctx, RemoteWidget.class)
                    .setAction(ACTION)
                    .putExtra("key", KEYS[i]);
            PendingIntent pi = PendingIntent.getBroadcast(
                    ctx, i, in, PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
            rv.setOnClickPendingIntent(IDS[i], pi);
        }
        mgr.updateAppWidget(widgetIds, rv);
    }

    @Override
    public void onUpdate(Context ctx, AppWidgetManager mgr, int[] ids) {
        render(ctx, mgr, ids);
    }

    @Override
    public void onReceive(Context ctx, Intent intent) {
        super.onReceive(ctx, intent);
        if (ACTION.equals(intent.getAction())) {
            String key = intent.getStringExtra("key");
            if (key != null) Roku.press(ctx, key, goAsync());
        }
    }
}
EOF

cat > "$PKG_DIR/PowerTile.java" <<'EOF'
package app.rokuremote;

import android.service.quicksettings.Tile;
import android.service.quicksettings.TileService;

public class PowerTile extends TileService {
    @Override
    public void onStartListening() {
        Tile t = getQsTile();
        if (t == null) return;
        t.setState(Tile.STATE_INACTIVE);
        t.updateTile();
    }

    @Override
    public void onClick() {
        Roku.press(this, "Power", null);
    }
}
EOF

cat > "$PKG_DIR/MainActivity.java" <<'EOF'
package app.rokuremote;

import android.app.Activity;
import android.appwidget.AppWidgetManager;
import android.content.Intent;
import android.os.Bundle;
import android.text.InputType;
import android.view.View;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.widget.Toast;

/** One field: the Roku's IP. Also acts as the widget's setup screen. */
public class MainActivity extends Activity {
    private int widgetId = AppWidgetManager.INVALID_APPWIDGET_ID;

    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        setResult(RESULT_CANCELED);

        Intent i = getIntent();
        if (i != null) {
            widgetId = i.getIntExtra(AppWidgetManager.EXTRA_APPWIDGET_ID,
                    AppWidgetManager.INVALID_APPWIDGET_ID);
        }

        // Adding a widget when the IP is already saved needs no screen at all.
        if (widgetId != AppWidgetManager.INVALID_APPWIDGET_ID && !Roku.host(this).isEmpty()) {
            finishSetup();
            return;
        }

        int p = (int) (24 * getResources().getDisplayMetrics().density);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(p, p * 2, p, p);

        TextView label = new TextView(this);
        label.setText("Roku IP address (Settings > Network > About on the Roku)");
        root.addView(label);

        final EditText ip = new EditText(this);
        ip.setHint("192.168.1.50");
        ip.setInputType(InputType.TYPE_CLASS_TEXT);
        ip.setText(Roku.host(this));
        root.addView(ip);

        Button save = new Button(this);
        save.setText("Save");
        root.addView(save);

        Button test = new Button(this);
        test.setText("Test (sends Home)");
        root.addView(test);

        save.setOnClickListener(new View.OnClickListener() {
            @Override public void onClick(View v) {
                String h = clean(ip.getText().toString());
                if (h.isEmpty()) {
                    Toast.makeText(MainActivity.this, "Enter an IP address", Toast.LENGTH_SHORT).show();
                    return;
                }
                Roku.saveHost(MainActivity.this, h);
                if (widgetId != AppWidgetManager.INVALID_APPWIDGET_ID) {
                    finishSetup();
                } else {
                    Toast.makeText(MainActivity.this, "Saved", Toast.LENGTH_SHORT).show();
                }
            }
        });

        test.setOnClickListener(new View.OnClickListener() {
            @Override public void onClick(View v) {
                Roku.saveHost(MainActivity.this, clean(ip.getText().toString()));
                Roku.press(MainActivity.this, "Home", null);
            }
        });

        setContentView(root);
    }

    private static String clean(String s) {
        s = s.trim().replace("http://", "");
        int slash = s.indexOf('/');
        if (slash >= 0) s = s.substring(0, slash);
        int colon = s.indexOf(':');
        if (colon >= 0) s = s.substring(0, colon);
        return s;
    }

    private void finishSetup() {
        // A widget with a setup screen is not drawn until the app draws it once.
        RemoteWidget.render(this, AppWidgetManager.getInstance(this), new int[]{widgetId});
        setResult(RESULT_OK, new Intent().putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, widgetId));
        finish();
    }
}
EOF

# ---------------------------------------------------------------- Resources
cat > app/src/main/res/xml/widget_info.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<appwidget-provider xmlns:android="http://schemas.android.com/apk/res/android"
    android:minWidth="250dp"
    android:minHeight="320dp"
    android:targetCellWidth="4"
    android:targetCellHeight="5"
    android:resizeMode="horizontal|vertical"
    android:updatePeriodMillis="0"
    android:widgetCategory="home_screen|keyguard"
    android:initialLayout="@layout/widget"
    android:previewLayout="@layout/widget"
    android:configure="app.rokuremote.MainActivity" />
EOF

cat > app/src/main/res/values/styles.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<resources>
    <style name="Key" parent="">
        <item name="android:background">@drawable/key_bg</item>
        <item name="android:textColor">#FFFFFF</item>
        <item name="android:textSize">18sp</item>
        <item name="android:textAllCaps">false</item>
        <item name="android:minWidth">0dp</item>
        <item name="android:minHeight">0dp</item>
        <item name="android:padding">0dp</item>
    </style>
</resources>
EOF

cat > app/src/main/res/drawable/key_bg.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<shape xmlns:android="http://schemas.android.com/apk/res/android" android:shape="rectangle">
    <solid android:color="#3A3A4A" />
    <corners android:radius="14dp" />
</shape>
EOF

cat > app/src/main/res/drawable/widget_bg.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<shape xmlns:android="http://schemas.android.com/apk/res/android" android:shape="rectangle">
    <solid android:color="#CC1B1B24" />
    <corners android:radius="24dp" />
</shape>
EOF

cat > app/src/main/res/drawable/ic_power.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<vector xmlns:android="http://schemas.android.com/apk/res/android"
    android:width="24dp" android:height="24dp"
    android:viewportWidth="24" android:viewportHeight="24">
    <path android:fillColor="#FFFFFF"
        android:pathData="M13,3h-2v10h2V3zM17.83,5.17l-1.42,1.42C17.99,7.86 19,9.81 19,12c0,3.87 -3.13,7 -7,7s-7,-3.13 -7,-7c0,-2.19 1.01,-4.14 2.58,-5.42L6.17,5.17C4.23,6.82 3,9.26 3,12c0,4.97 4.03,9 9,9s9,-4.03 9,-9C21,9.26 19.77,6.82 17.83,5.17z" />
</vector>
EOF

cat > app/src/main/res/drawable/ic_launcher.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<vector xmlns:android="http://schemas.android.com/apk/res/android"
    android:width="108dp" android:height="108dp"
    android:viewportWidth="24" android:viewportHeight="24">
    <path android:fillColor="#662D91"
        android:pathData="M12,12m-12,0a12,12 0,1 1,24 0a12,12 0,1 1,-24 0" />
    <group android:scaleX="0.6" android:scaleY="0.6" android:pivotX="12" android:pivotY="12">
        <path android:fillColor="#FFFFFF"
            android:pathData="M13,3h-2v10h2V3zM17.83,5.17l-1.42,1.42C17.99,7.86 19,9.81 19,12c0,3.87 -3.13,7 -7,7s-7,-3.13 -7,-7c0,-2.19 1.01,-4.14 2.58,-5.42L6.17,5.17C4.23,6.82 3,9.26 3,12c0,4.97 4.03,9 9,9s9,-4.03 9,-9C21,9.26 19.77,6.82 17.83,5.17z" />
    </group>
</vector>
EOF

cat > app/src/main/res/layout/widget.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<LinearLayout xmlns:android="http://schemas.android.com/apk/res/android"
    android:layout_width="match_parent"
    android:layout_height="match_parent"
    android:background="@drawable/widget_bg"
    android:orientation="vertical"
    android:padding="8dp">

    <!-- Row 1: power, home, back, options -->
    <LinearLayout android:layout_width="match_parent" android:layout_height="0dp" android:layout_weight="1" android:orientation="horizontal">
        <Button android:id="@+id/k_power" style="@style/Key" android:layout_width="0dp" android:layout_height="match_parent" android:layout_weight="1" android:layout_margin="3dp" android:text="⏻" />
        <Button android:id="@+id/k_home" style="@style/Key" android:layout_width="0dp" android:layout_height="match_parent" android:layout_weight="1" android:layout_margin="3dp" android:text="⌂" />
        <Button android:id="@+id/k_back" style="@style/Key" android:layout_width="0dp" android:layout_height="match_parent" android:layout_weight="1" android:layout_margin="3dp" android:text="↩" />
        <Button android:id="@+id/k_info" style="@style/Key" android:layout_width="0dp" android:layout_height="match_parent" android:layout_weight="1" android:layout_margin="3dp" android:text="✱" />
    </LinearLayout>

    <!-- Row 2: up -->
    <LinearLayout android:layout_width="match_parent" android:layout_height="0dp" android:layout_weight="1" android:orientation="horizontal">
        <View android:layout_width="0dp" android:layout_height="match_parent" android:layout_weight="1" />
        <Button android:id="@+id/k_up" style="@style/Key" android:layout_width="0dp" android:layout_height="match_parent" android:layout_weight="1" android:layout_margin="3dp" android:text="▲" />
        <View android:layout_width="0dp" android:layout_height="match_parent" android:layout_weight="1" />
    </LinearLayout>

    <!-- Row 3: left, ok, right -->
    <LinearLayout android:layout_width="match_parent" android:layout_height="0dp" android:layout_weight="1" android:orientation="horizontal">
        <Button android:id="@+id/k_left" style="@style/Key" android:layout_width="0dp" android:layout_height="match_parent" android:layout_weight="1" android:layout_margin="3dp" android:text="◀" />
        <Button android:id="@+id/k_select" style="@style/Key" android:layout_width="0dp" android:layout_height="match_parent" android:layout_weight="1" android:layout_margin="3dp" android:text="OK" />
        <Button android:id="@+id/k_right" style="@style/Key" android:layout_width="0dp" android:layout_height="match_parent" android:layout_weight="1" android:layout_margin="3dp" android:text="▶" />
    </LinearLayout>

    <!-- Row 4: down -->
    <LinearLayout android:layout_width="match_parent" android:layout_height="0dp" android:layout_weight="1" android:orientation="horizontal">
        <View android:layout_width="0dp" android:layout_height="match_parent" android:layout_weight="1" />
        <Button android:id="@+id/k_down" style="@style/Key" android:layout_width="0dp" android:layout_height="match_parent" android:layout_weight="1" android:layout_margin="3dp" android:text="▼" />
        <View android:layout_width="0dp" android:layout_height="match_parent" android:layout_weight="1" />
    </LinearLayout>

    <!-- Row 5: rewind, play/pause, forward, replay -->
    <LinearLayout android:layout_width="match_parent" android:layout_height="0dp" android:layout_weight="1" android:orientation="horizontal">
        <Button android:id="@+id/k_rev" style="@style/Key" android:layout_width="0dp" android:layout_height="match_parent" android:layout_weight="1" android:layout_margin="3dp" android:text="⏪" />
        <Button android:id="@+id/k_play" style="@style/Key" android:layout_width="0dp" android:layout_height="match_parent" android:layout_weight="1" android:layout_margin="3dp" android:text="⏯" />
        <Button android:id="@+id/k_fwd" style="@style/Key" android:layout_width="0dp" android:layout_height="match_parent" android:layout_weight="1" android:layout_margin="3dp" android:text="⏩" />
        <Button android:id="@+id/k_replay" style="@style/Key" android:layout_width="0dp" android:layout_height="match_parent" android:layout_weight="1" android:layout_margin="3dp" android:text="↺" />
    </LinearLayout>

    <!-- Row 6: volume (works on Roku TVs / devices that support it) -->
    <LinearLayout android:layout_width="match_parent" android:layout_height="0dp" android:layout_weight="1" android:orientation="horizontal">
        <Button android:id="@+id/k_mute" style="@style/Key" android:layout_width="0dp" android:layout_height="match_parent" android:layout_weight="1" android:layout_margin="3dp" android:text="Mute" />
        <Button android:id="@+id/k_voldown" style="@style/Key" android:layout_width="0dp" android:layout_height="match_parent" android:layout_weight="1" android:layout_margin="3dp" android:text="Vol −" />
        <Button android:id="@+id/k_volup" style="@style/Key" android:layout_width="0dp" android:layout_height="match_parent" android:layout_weight="1" android:layout_margin="3dp" android:text="Vol +" />
    </LinearLayout>
</LinearLayout>
EOF

echo
echo "Created project in: $(pwd)"
echo "Next: push it to a new GitHub repo (main branch). The Actions run builds the APK"
echo "and publishes it under the repo's Releases."
