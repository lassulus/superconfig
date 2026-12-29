package us.lassul.assist;

import android.content.Context;
import android.graphics.Color;
import android.graphics.Insets;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.InsetDrawable;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowInsets;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.TextView;

/**
 * The call screen over the page while a call runs: a state line, the call time, Mute, a big red
 * Hang up and a small Chat that reveals the page. With the page revealed, a slim bar at the top
 * leads back and hangs up. Only views; MainActivity decides what shows.
 */
final class CallScreen {
    interface Actions {
        void hangUp();

        void mute();

        void chat();

        void back();
    }

    final LinearLayout root;
    final View screen;
    private final View bar;
    private final TextView state;
    private final TextView time;
    private final Button mute;
    private final TextView barText;
    private final float density;

    CallScreen(Context context, View page, final Actions actions) {
        density = context.getResources().getDisplayMetrics().density;

        Button chat = button(context, "Chat", 0x00000000, Color.LTGRAY, 16);
        chat.setContentDescription("Chat: show the page");
        chat.setPadding(dp(16), 0, dp(16), 0);
        LinearLayout.LayoutParams chatParams = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, dp(64));
        chatParams.gravity = Gravity.END;

        state = text(context, 24, Color.LTGRAY);
        time = text(context, 48, Color.WHITE);
        LinearLayout info = new LinearLayout(context);
        info.setOrientation(LinearLayout.VERTICAL);
        info.setGravity(Gravity.CENTER);
        info.addView(state);
        info.addView(time);

        mute = round(context, "Mute", 0xff333333, 72);
        Button hangUp = round(context, "Hang up", 0xffd32f2f, 96);
        hangUp.setContentDescription("Hang up");
        LinearLayout buttons = new LinearLayout(context);
        buttons.setGravity(Gravity.CENTER);
        buttons.setPadding(0, 0, 0, dp(24));
        buttons.addView(mute, new LinearLayout.LayoutParams(dp(72), dp(72)));
        LinearLayout.LayoutParams hangUpParams = new LinearLayout.LayoutParams(dp(96), dp(96));
        hangUpParams.leftMargin = dp(40);
        // The Mute's width again on the right, so Hang up sits in the middle.
        hangUpParams.rightMargin = dp(112);
        buttons.addView(hangUp, hangUpParams);

        LinearLayout screen = new LinearLayout(context);
        screen.setOrientation(LinearLayout.VERTICAL);
        screen.setBackgroundColor(0xff111111);
        // Touches stop here, not at the page below.
        screen.setClickable(true);
        screen.addView(chat, chatParams);
        screen.addView(info, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1));
        screen.addView(buttons);
        this.screen = screen;

        barText = text(context, 16, Color.WHITE);
        barText.setGravity(Gravity.CENTER_VERTICAL);
        barText.setPadding(dp(16), 0, dp(16), 0);
        barText.setClickable(true);
        barText.setFocusable(true);
        Button barHangUp = button(context, "Hang up", 0, Color.WHITE, 16);
        GradientDrawable pill = new GradientDrawable();
        pill.setColor(0xffd32f2f);
        pill.setCornerRadius(dp(24));
        barHangUp.setBackground(new InsetDrawable(pill, dp(4), dp(8), dp(8), dp(8)));
        barHangUp.setContentDescription("Hang up");
        barHangUp.setPadding(dp(20), 0, dp(24), 0);
        LinearLayout bar = new LinearLayout(context);
        bar.setBackgroundColor(0xff1b5e20);
        bar.addView(barText, new LinearLayout.LayoutParams(0, dp(64), 1));
        bar.addView(barHangUp, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, dp(64)));
        this.bar = bar;

        FrameLayout content = new FrameLayout(context);
        content.addView(page);
        content.addView(screen);
        root = new LinearLayout(context);
        root.setOrientation(LinearLayout.VERTICAL);
        root.addView(bar);
        root.addView(content, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1));
        root.setOnApplyWindowInsetsListener(new View.OnApplyWindowInsetsListener() {
            @Override
            public WindowInsets onApplyWindowInsets(View view, WindowInsets insets) {
                Insets bars = insets.getInsets(
                        WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
                CallScreen.this.screen.setPadding(bars.left, bars.top, bars.right, bars.bottom);
                CallScreen.this.bar.setPadding(bars.left, bars.top, bars.right, 0);
                return insets;
            }
        });

        hangUp.setOnClickListener(click(actions, 0));
        barHangUp.setOnClickListener(click(actions, 0));
        mute.setOnClickListener(click(actions, 1));
        chat.setOnClickListener(click(actions, 2));
        barText.setOnClickListener(click(actions, 3));
        show(false, false, null, "", null, "");
    }

    /**
     * cover: the screen over the page; bar: the bar above it. stateLine null hides it, muted null
     * hides Mute (a page without callState).
     */
    void show(boolean cover, boolean showBar, String stateLine, String callTime, Boolean muted, String barLine) {
        screen.setVisibility(cover ? View.VISIBLE : View.GONE);
        bar.setVisibility(showBar ? View.VISIBLE : View.GONE);
        state.setVisibility(stateLine == null ? View.GONE : View.VISIBLE);
        state.setText(stateLine);
        time.setText(callTime);
        mute.setVisibility(muted == null ? View.INVISIBLE : View.VISIBLE);
        String label = Boolean.TRUE.equals(muted) ? "Unmute" : "Mute";
        mute.setText(label);
        mute.setContentDescription(label);
        barText.setText(barLine);
        barText.setContentDescription(barLine + ", back to the call screen");
    }

    private View.OnClickListener click(final Actions actions, final int which) {
        return new View.OnClickListener() {
            @Override
            public void onClick(View view) {
                switch (which) {
                    case 0:
                        actions.hangUp();
                        break;
                    case 1:
                        actions.mute();
                        break;
                    case 2:
                        actions.chat();
                        break;
                    default:
                        actions.back();
                }
            }
        };
    }

    private Button round(Context context, String label, int color, int size) {
        Button button = button(context, label, color, Color.WHITE, 16);
        GradientDrawable circle = new GradientDrawable();
        circle.setShape(GradientDrawable.OVAL);
        circle.setColor(color);
        button.setBackground(circle);
        button.setMinimumWidth(dp(size));
        button.setMinimumHeight(dp(size));
        return button;
    }

    private Button button(Context context, String label, int color, int textColor, int sp) {
        Button button = new Button(context);
        button.setText(label);
        button.setAllCaps(false);
        button.setTextColor(textColor);
        button.setTextSize(sp);
        button.setBackgroundColor(color);
        button.setStateListAnimator(null);
        button.setMinWidth(dp(64));
        button.setMinHeight(dp(64));
        button.setPadding(0, 0, 0, 0);
        return button;
    }

    private TextView text(Context context, int sp, int color) {
        TextView text = new TextView(context);
        text.setTextSize(sp);
        text.setTextColor(color);
        text.setGravity(Gravity.CENTER);
        return text;
    }

    private int dp(float value) {
        return Math.round(value * density);
    }
}
