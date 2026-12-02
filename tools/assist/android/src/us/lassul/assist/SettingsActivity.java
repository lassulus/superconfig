package us.lassul.assist;

import android.app.Activity;
import android.graphics.Color;
import android.os.Bundle;
import android.text.InputType;
import android.view.View;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

/** Setup: the TV URL. */
public class SettingsActivity extends Activity {
    private TextView status;
    private EditText tvUrl;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        getActionBar().setDisplayHomeAsUpEnabled(true);
        int pad = (int) (16 * getResources().getDisplayMetrics().density);
        LinearLayout layout = new LinearLayout(this);
        layout.setOrientation(LinearLayout.VERTICAL);

        status = new TextView(this);
        status.setPadding(0, 0, 0, pad);
        layout.addView(status);

        tvUrl = new EditText(this);
        tvUrl.setHint("TV URL");
        tvUrl.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        tvUrl.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        tvUrl.setText(Tv.url(this));
        layout.addView(tvUrl);
        layout.addView(button("Save TV URL", new View.OnClickListener() {
            @Override
            public void onClick(View view) {
                String url = Tv.parse(tvUrl.getText().toString(), false);
                if (url == null) {
                    Toast.makeText(SettingsActivity.this, "Not a URL", Toast.LENGTH_SHORT).show();
                    return;
                }
                Tv.saveUrl(SettingsActivity.this, url);
                tvUrl.setText(url);
                refresh();
            }
        }));

        TextView help = new TextView(this);
        help.setPadding(0, pad, 0, 0);
        help.setTextColor(Color.parseColor("#8a8a8a"));
        help.setText("The TV URL is the TV page with its secret path, https://glotz.lassul.us/…/;"
                + " sharing a glotz.lassul.us link with Assist sets it too.");
        layout.addView(help);

        ScrollView scroll = new ScrollView(this);
        scroll.addView(layout);
        Ui.fitBars(this, scroll, pad);
        setContentView(scroll);
    }

    @Override
    protected void onResume() {
        super.onResume();
        refresh();
    }

    @Override
    public boolean onNavigateUp() {
        finish();
        return true;
    }

    private void refresh() {
        status.setText("TV URL: " + (Tv.url(this) != null ? "set" : "missing"));
    }

    private Button button(String label, View.OnClickListener action) {
        Button button = new Button(this);
        button.setText(label);
        button.setOnClickListener(action);
        return button;
    }
}
