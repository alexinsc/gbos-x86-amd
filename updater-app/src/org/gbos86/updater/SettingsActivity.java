package org.gbos86.updater;

import android.app.Activity;
import android.os.Bundle;
import android.text.InputType;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.Switch;
import android.widget.TextView;

import org.gbos86.updater.ui.M3;
import org.gbos86.updater.ui.M3Theme;

/**
 * Settings (Material 3): top app bar with Back, General and Boot options tabs, Appearance (system colors), Icon packs,
 * App access (hide launcher icon when Settings entry is active), and Update source.
 */
public class SettingsActivity extends Activity {
    private LinearLayout contentCol;
    private static final int GENERAL = 0, EXPERIMENTAL = 1;
    private int tab;

    @Override
    protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        M3Theme.applyWindowTheme(this);

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(0, 0, 0, M3.dp(this, 24));

        View appBar = M3.topAppBar(this, "Settings", R.drawable.ic_arrow_back, "Back", v -> finish());

        int first = saved != null ? saved.getInt("tab", GENERAL) : GENERAL;
        LinearLayout tabs = M3.tabs(this, new String[] {"General", "Boot options"}, first, this::show);
        root.addView(tabs);
        addMarginBottom(tabs, 16);

        contentCol = new LinearLayout(this);
        contentCol.setOrientation(LinearLayout.VERTICAL);
        root.addView(contentCol);

        TextView credit = M3.bodySmall(this, "gbOS86 Control • Based on gbOS86 Updater (linuxkid473) & Dessert Toolbox (Stark869)");
        credit.setGravity(android.view.Gravity.CENTER_HORIZONTAL);
        credit.setPadding(0, M3.dp(this, 24), 0, 0);
        root.addView(credit, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        setContentView(M3.screen(this, appBar, root, 720));
        show(first);
    }

    private void addMarginBottom(View v, int dp) {
        LinearLayout.LayoutParams lp = (LinearLayout.LayoutParams) v.getLayoutParams();
        if (lp == null) lp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.bottomMargin = M3.dp(this, dp);
        v.setLayoutParams(lp);
    }

    @Override
    protected void onSaveInstanceState(Bundle out) {
        super.onSaveInstanceState(out);
        out.putInt("tab", tab);
    }

    private void show(int index) {
        tab = index;
        contentCol.removeAllViews();
        if (index == EXPERIMENTAL) experimental();
        else general();
    }

    private LinearLayout card(String label, String title) {
        LinearLayout card = M3.card(this, 24);
        card.addView(M3.eyebrow(this, label));
        TextView t = M3.titleLarge(this, title);
        t.setPadding(0, M3.dp(this, 4), 0, M3.dp(this, 8));
        card.addView(t);
        return card;
    }

    private void general() {
        LinearLayout schedCard = card("Automatic checks", "Background updates");
        schedCard.addView(checkTile("Check for updates at boot", Prefs.CHECK_BOOT, true,
                "Checks the signed feed automatically when the laptop finishes starting."));
        schedCard.addView(checkTile("Check once a day", Prefs.CHECK_DAILY, true,
                "Schedules a low-power background check every 24 hours."));
        contentCol.addView(schedCard);
        addMarginBottom(schedCard, 16);

        LinearLayout storageCard = card("Storage", "Disk maintenance");
        storageCard.addView(checkTile("Prune old boot logs when space is tight", Prefs.PRUNE_LOGS, false,
                "Deletes older boot logs from GBOSSYS if needed before staging an update. The newest 3 boots' logs are always kept."));
        contentCol.addView(storageCard);
        addMarginBottom(storageCard, 16);

        LinearLayout featCard = card("Google builds", "Google system image");
        featCard.addView(checkTile("Download new Google builds from Google", Prefs.EXP_GOOGLE, Prefs.GOOGLE_DIRECT_DEFAULT,
                "When an update brings a new Google build (super.img), reads Google's official recovery image from dl.google.com, "
                        + "extracts only needed partitions, verifies hashes, and rebuilds super.img locally."));
        contentCol.addView(featCard);
        addMarginBottom(featCard, 16);

        LinearLayout lookCard = card("Appearance", "Colors");
        lookCard.addView(checkTile("Use the system colors", M3Theme.SYSTEM_COLORS, false,
                "Follows your wallpaper's colors (Android 12+). Off: gbOS86's own palette."));
        contentCol.addView(lookCard);
        addMarginBottom(lookCard, 16);

        View iconCard = IconPacks.card(this);
        contentCol.addView(iconCard);
        addMarginBottom(iconCard, 16);

        LinearLayout appCard = card("App access", "Where gbOS86 Control appears");
        final boolean entry = Launcher.settingsEntry(this);
        final boolean[] quiet = {false};
        final Switch[] hideSw = new Switch[1];
        final TextView[] hideMsg = new TextView[1];
        final LinearLayout hideTile = M3.switchTile(this, "Hide from the app list", Launcher.hidden(this), entry
                ? "Settings > System > Software update > gbOS86 updates opens this app, so its icon can be hidden."
                : "Not available: Settings has no \"gbOS86 updates\" entry on this system (SETTINGS_UPDATER=0 in gbos.cfg turns it off).",
                (sw, on) -> {
                    if (quiet[0]) return;
                    View tile = (View) sw.getParent();
                    M3.setTileEnabled(tile, false);
                    new Thread(() -> {
                        String m = Launcher.setHidden(this, on);
                        runOnUiThread(() -> {
                            hideMsg[0].setText(m);
                            quiet[0] = true;
                            hideSw[0].setChecked(Launcher.hidden(this));
                            quiet[0] = false;
                            M3.setTileEnabled(tile, Launcher.settingsEntry(this) || Launcher.hidden(this));
                        });
                    }).start();
                }, hideSw, hideMsg);
        M3.setTileEnabled(hideTile, entry || Launcher.hidden(this));
        appCard.addView(hideTile);
        contentCol.addView(appCard);
        addMarginBottom(appCard, 16);

        LinearLayout sourceCard = card("Update source", "Release repository");
        TextView srcDesc = M3.body(this, "The GitHub repository whose releases hold gbOS86's updates (OWNER/NAME). Whatever the source, this laptop "
                + "installs only updates signed with the key in its gbos/sysupdate.pub.");
        srcDesc.setPadding(0, 0, 0, M3.dp(this, 16));
        sourceCard.addView(srcDesc);

        final EditText src = new EditText(this);
        src.setSingleLine(true);
        src.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        src.setText(Prefs.source(this));
        src.setHint("OWNER/NAME");
        sourceCard.addView(M3.textField(this, "Repository", src));

        final TextView srcMsg = M3.bodySmall(this, "");
        srcMsg.setPadding(0, M3.dp(this, 8), 0, 0);
        srcMsg.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);

        ViewGroup btnRow = M3.buttonRow(this);
        btnRow.setPadding(0, M3.dp(this, 12), 0, 0);
        Button saveBtn = M3.filledButton(this, "Save source", v -> {
            String s = src.getText().toString().trim();
            if (!Prefs.validSource(s)) {
                srcMsg.setText("Enter as OWNER/NAME, for example alexinsc/gbos-x86-amd.");
                srcMsg.setTextColor(M3Theme.error(this));
                return;
            }
            Prefs.get(this).edit().putString(Prefs.SOURCE, s.equals(BuildInfo.DEFAULT_REPO) ? "" : s).apply();
            M3.symbols(srcMsg, "✓ Saved.");
            srcMsg.setTextColor(M3Theme.success(this));
        });
        Button defBtn = M3.outlinedButton(this, "Restore default", v -> {
            Prefs.get(this).edit().remove(Prefs.SOURCE).apply();
            src.setText(Prefs.source(this));
            srcMsg.setText(BuildInfo.DEFAULT_REPO.isEmpty() ? "This app was built without a default source." : "Restored to default source.");
            srcMsg.setTextColor(M3Theme.onSurfaceVariant(this));
        });
        btnRow.addView(saveBtn);
        btnRow.addView(defBtn);
        sourceCard.addView(btnRow);
        sourceCard.addView(srcMsg);
        contentCol.addView(sourceCard);
    }

    private void experimental() {
        LinearLayout warnCard = M3.card(this, 20);
        warnCard.setBackground(M3.roundRectBorder(M3Theme.warningContainer(this), M3Theme.warning(this), M3.dp(this, 1), M3.dp(this, 20)));
        TextView warnEyebrow = M3.eyebrow(this, "GBOS.CFG EDITOR");
        warnEyebrow.setTextColor(M3Theme.onWarningContainer(this));
        warnCard.addView(warnEyebrow);
        TextView warnTitle = M3.titleLarge(this, "Boot options");
        warnTitle.setTextColor(M3Theme.onWarningContainer(this));
        warnTitle.setPadding(0, M3.dp(this, 4), 0, M3.dp(this, 6));
        warnCard.addView(warnTitle);
        TextView warn = M3.body(this, "Changes are validated and written to gbos.cfg on GBOSSYS. They take effect on the next reboot.");
        warn.setTextColor(M3Theme.onWarningContainer(this));
        warnCard.addView(warn);
        contentCol.addView(warnCard);
        addMarginBottom(warnCard, 16);

        contentCol.addView(BootOptions.card(this));
    }

    private View checkTile(String label, final String key, boolean def, String help) {
        LinearLayout l = new LinearLayout(this);
        l.setOrientation(LinearLayout.VERTICAL);
        l.setPadding(0, M3.dp(this, 6), 0, M3.dp(this, 6));

        CheckBox cb = new CheckBox(this);
        cb.setText(label);
        cb.setTextSize(15);
        cb.setTextColor(M3Theme.onSurface(this));
        cb.setChecked(Prefs.get(this).getBoolean(key, def));
        cb.setOnCheckedChangeListener((b, on) -> {
            Prefs.get(this).edit().putBoolean(key, on).apply();
            if (key.equals(Prefs.CHECK_BOOT) || key.equals(Prefs.CHECK_DAILY)) CheckJob.schedule(this, false);
        });
        l.addView(cb);

        if (help != null) {
            TextView h = M3.bodySmall(this, help);
            h.setPadding(M3.dp(this, 32), M3.dp(this, 2), 0, M3.dp(this, 4));
            l.addView(h);
        }
        return l;
    }
}
