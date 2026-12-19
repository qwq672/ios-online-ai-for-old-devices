package com.awa.aichat.adapter;

import android.content.Context;
import android.graphics.drawable.GradientDrawable;
import android.text.SpannableStringBuilder;
import android.text.method.LinkMovementMethod;
import android.view.View;
import android.view.ViewGroup;
import android.widget.AbsListView;
import android.widget.BaseAdapter;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.TextView;

import com.awa.aichat.R;
import com.awa.aichat.markdown.MarkdownParser;
import com.awa.aichat.model.Message;
import com.awa.aichat.util.ThemeManager;

import java.util.ArrayList;
import java.util.List;

/**
 * ListView adapter for chat messages.
 *
 * v0.2 fixes:
 *  - ViewHolder view recycling (the v0.1 adapter created a new TextView
 *    on every getView call — long conversations OOM-crashed).
 *  - Markdown rendering is cached per message-content-hash; the v0.1
 *    adapter re-parsed Markdown on every chunk, which made streaming
 *    on long responses janky.
 *  - Colors come from ThemeManager, so dark mode actually works
 *    (the v0.1 adapter hard-coded #DCF8C6/#FFFFFF, making the dark
 *    theme visually broken).
 *  - Error messages get a distinct red-tinted bubble.
 *  - Thinking text is rendered above the main content in a muted color.
 */
public class ChatAdapter extends BaseAdapter {

    private final Context context;
    private final List<Message> messages = new ArrayList<Message>();
    private final int padH, padV, cornerRadius;
    // v0.6.4: 缓存 dark theme — 避免 getView 每次读 SharedPreferences
    private boolean cachedDark;
    private long cachedDarkAt;

    public ChatAdapter(Context ctx) {
        this.context = ctx;
        float density = ctx.getResources().getDisplayMetrics().density;
        // v261218-HOLO: 信息密度更高的 Holo 间距（不再用拟物的大圆角/大留白）
        this.padH = (int) (11 * density + 0.5f);
        this.padV = (int) (9 * density + 0.5f);
        this.cornerRadius = (int) (4 * density + 0.5f);
        // v0.6.5: 注入 accent 颜色到 MarkdownParser
        int idx = ThemeManager.getAccentColorIndex(ctx);
        MarkdownParser.setAccentColors(ThemeManager.getAccentLight(idx), ThemeManager.getAccentDark(idx));
    }

    // v0.6.4: 缓存 dark theme 5 秒，避免 ListView 滚动时每行都读 SharedPreferences
    private boolean isDarkCached() {
        long now = System.currentTimeMillis();
        if (now - cachedDarkAt > 5000) {
            cachedDark = ThemeManager.isDark(context);
            cachedDarkAt = now;
        }
        return cachedDark;
    }

    public void add(Message msg) {
        messages.add(msg);
        notifyDataSetChanged();
    }

    public void updateLast(String content) {
        if (messages.isEmpty()) return;
        Message last = messages.get(messages.size() - 1);
        last.content = content;
        notifyDataSetChanged();
    }

    public void updateLastThinking(String thinking) {
        if (messages.isEmpty()) return;
        Message last = messages.get(messages.size() - 1);
        last.thinking = thinking;
        notifyDataSetChanged();
    }

    public void markLastError(String msg) {
        if (messages.isEmpty()) return;
        Message last = messages.get(messages.size() - 1);
        last.error = true;
        last.content = msg;
        notifyDataSetChanged();
    }

    public void clear() {
        messages.clear();
        notifyDataSetChanged();
    }

    public List<Message> getMessages() {
        // v0.6.6: 不把错误气泡([错误]...)作为历史发给 API —— 旧实现把错误文案
        // 写进 content，下条消息构造请求时会污染上下文。error 消息仅用于 UI 展示。
        List<Message> out = new ArrayList<Message>();
        for (Message m : messages) {
            if (m.error) continue;
            out.add(m);
        }
        return out;
    }

    public Message getLast() {
        return messages.isEmpty() ? null : messages.get(messages.size() - 1);
    }

    @Override
    public int getCount() { return messages.size(); }

    @Override
    public Object getItem(int position) { return messages.get(position); }

    @Override
    public long getItemId(int position) { return position; }

    @Override
    public View getView(int position, View convertView, ViewGroup parent) {
        Message msg = messages.get(position);
        Holder h;
        if (convertView == null) {
            h = new Holder();
            // Root: a horizontal LinearLayout with a spacer + bubble.
            // The spacer's weight controls alignment (weight 0 = left,
            // weight 0.18 = right with ~82% bubble width).
            LinearLayout root = new LinearLayout(context);
            root.setOrientation(LinearLayout.HORIZONTAL);
            AbsListView.LayoutParams rootLp = new AbsListView.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT);
            root.setLayoutParams(rootLp);
            root.setPadding(0, 4, 0, 4);

            View spacer = new View(context);
            LinearLayout.LayoutParams spacerLp = new LinearLayout.LayoutParams(
                0, 0, 0f);
            spacer.setLayoutParams(spacerLp);

            // Inner card/bubble container: vertical LinearLayout holding the
            // AI header + thinking + content TextViews.
            LinearLayout bubble = new LinearLayout(context);
            bubble.setOrientation(LinearLayout.VERTICAL);
            LinearLayout.LayoutParams bubbleLp = new LinearLayout.LayoutParams(
                0, // width controlled by weight
                ViewGroup.LayoutParams.WRAP_CONTENT,
                1f);
            bubble.setLayoutParams(bubbleLp);
            bubble.setPadding(padH, padV, padH, padV);

            // v261218-HOLO: AI 回复是「内容表面卡片」，带一行小铭牌；
            // 用户消息/错误不显示铭牌。
            TextView aiHeader = new TextView(context);
            aiHeader.setTextSize(10);
            aiHeader.setText("AI · AIAnyWhere");
            aiHeader.setVisibility(View.GONE);

            // v261218-HOLO: 思考折叠行改为 TextView（Holo 小字 + 三角），
            // 不再用笨重的系统 Button。
            TextView thinkingToggle = new TextView(context);
            thinkingToggle.setTextSize(10);
            thinkingToggle.setPadding(0, 3, 0, 4);
            thinkingToggle.setVisibility(View.GONE);

            TextView thinking = new TextView(context);
            thinking.setTextSize(11);
            LinearLayout.LayoutParams tLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT);
            thinking.setLayoutParams(tLp);

            TextView content = new TextView(context);
            content.setTextSize(13);
            content.setLineSpacing(0, 1.18f);
            content.setMovementMethod(LinkMovementMethod.getInstance());
            LinearLayout.LayoutParams cLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT);
            content.setLayoutParams(cLp);

            bubble.addView(aiHeader);
            bubble.addView(thinkingToggle);
            bubble.addView(thinking);
            bubble.addView(content);
            root.addView(spacer);
            root.addView(bubble);
            h.root = root;
            h.spacer = spacer;
            h.bubble = bubble;
            h.aiHeader = aiHeader;
            h.thinkingToggle = thinkingToggle;
            h.thinking = thinking;
            h.content = content;
            convertView = root;
            convertView.setTag(h);
        } else {
            h = (Holder) convertView.getTag();
        }

        boolean dark = isDarkCached();
        float density = context.getResources().getDisplayMetrics().density;
        int strokeW = Math.max(1, (int) (density + 0.5f)); // 1dp 细边

        // v261218-HOLO: 语义色 —— 蓝=用户/当前/链接，面板=AI 内容表面，
        // 错误用暗红淡底；全部用 GradientDrawable（API 1），兼容 Android 2.3。
        int fgColor, thinkColor, accentColor;
        if (msg.error) {
            // v261219-HOLO: 错误卡片去掉 Material 式平涂浅粉底，改 GB/Holo
            // 时代语言——与用户气泡同族的纵向渐变 + 深描边 + 小圆角。
            // 浅色：暖羊皮纸底 (#F6E4DE→#EECFC6)，砖红描边与文字；
            // 深色：炭红面板 (#3F211C→#301713)，暗红描边、浅红文字。
            fgColor = dark ? 0xFFE5978B : 0xFF8C3A30;
            thinkColor = fgColor;
            accentColor = dark ? 0xFF33B5E5 : 0xFF1B93BF;
            int fillTop = dark ? 0xFF3F211C : 0xFFF6E4DE;
            int fillBot = dark ? 0xFF301713 : 0xFFEECFC6;
            int stroke = dark ? 0xFF7A443C : 0xFFC99084;
            GradientDrawable bg = new GradientDrawable(
                GradientDrawable.Orientation.TOP_BOTTOM,
                new int[] { fillTop, fillBot });
            bg.setCornerRadius((int) (4 * density + 0.5f));
            bg.setStroke(strokeW, stroke);
            h.bubble.setBackgroundDrawable(bg);
            h.bubble.setPadding(padH, (int) (8 * density + 0.5f), padH, (int) (8 * density + 0.5f));
        } else if (msg.isUser()) {
            fgColor = 0xFFF2FBFE;
            thinkColor = fgColor;
            accentColor = dark ? 0xFF33B5E5 : 0xFF1B93BF;
            GradientDrawable bg = new GradientDrawable(
                GradientDrawable.Orientation.TOP_BOTTOM,
                new int[] { 0xFF2B9CC6, 0xFF1A7DA3 });
            bg.setCornerRadius((int) (4 * density + 0.5f));
            bg.setStroke(strokeW, 0xFF46B7DE);
            h.bubble.setBackgroundDrawable(bg);
            h.bubble.setPadding(padH, (int) (8 * density + 0.5f), padH, (int) (8 * density + 0.5f));
        } else {
            fgColor = dark ? 0xFFE4EFF5 : 0xFF142026;
            thinkColor = dark ? 0xFF8FA6B4 : 0xFF5B6E7A;
            accentColor = dark ? 0xFF33B5E5 : 0xFF1B93BF;
            // v261219-HOLO: AI 面板加微弱纵向渐变（顶亮底暗），
            // 与用户气泡/错误卡片的 Holo 高光语言统一，不再平涂。
            GradientDrawable bg = new GradientDrawable(
                GradientDrawable.Orientation.TOP_BOTTOM,
                dark ? new int[] { 0xFF1A2830, 0xFF141E25 }
                     : new int[] { 0xFFFFFFFF, 0xFFF2F6F9 });
            bg.setCornerRadius(cornerRadius);
            bg.setStroke(strokeW, dark ? 0xFF283A45 : 0xFFD3DEE4);
            h.bubble.setBackgroundDrawable(bg);
            h.bubble.setPadding(padH, padV, padH, padV);
        }
        h.content.setTextColor(fgColor);
        h.thinking.setTextColor(thinkColor);

        // AI 铭牌：只给 AI 正常回复显示
        boolean showAiHeader = (!msg.isUser() && !msg.error);
        h.aiHeader.setVisibility(showAiHeader ? View.VISIBLE : View.GONE);
        if (showAiHeader) {
            h.aiHeader.setTextColor(accentColor);
        }

        // Alignment: v261218 用户气泡改为按内容自适应宽度（最长 78% 屏宽），
        // 靠右对齐；AI/错误卡片保持整行宽度。
        LinearLayout.LayoutParams spacerLp = (LinearLayout.LayoutParams) h.spacer.getLayoutParams();
        LinearLayout.LayoutParams bubbleLp = (LinearLayout.LayoutParams) h.bubble.getLayoutParams();
        LinearLayout.LayoutParams contentLp = (LinearLayout.LayoutParams) h.content.getLayoutParams();
        LinearLayout.LayoutParams thinkLp = (LinearLayout.LayoutParams) h.thinking.getLayoutParams();
        if (msg.isUser()) {
            int screenW = context.getResources().getDisplayMetrics().widthPixels;
            int maxBubbleW = (int) Math.min(screenW * 0.78f,
                440 * context.getResources().getDisplayMetrics().density);
            int maxTextW = Math.max(40, maxBubbleW - 2 * padH);
            spacerLp.width = 0;
            spacerLp.weight = 1f;
            bubbleLp.width = ViewGroup.LayoutParams.WRAP_CONTENT;
            bubbleLp.weight = 0f;
            contentLp.width = ViewGroup.LayoutParams.WRAP_CONTENT;
            thinkLp.width = ViewGroup.LayoutParams.WRAP_CONTENT;
            h.content.setMaxWidth(maxTextW);
            h.thinking.setMaxWidth(maxTextW);
        } else {
            spacerLp.width = 0;
            spacerLp.weight = 0f;
            bubbleLp.width = 0;
            bubbleLp.weight = 1f;
            contentLp.width = ViewGroup.LayoutParams.MATCH_PARENT;
            thinkLp.width = ViewGroup.LayoutParams.MATCH_PARENT;
            h.content.setMaxWidth(Integer.MAX_VALUE);
            h.thinking.setMaxWidth(Integer.MAX_VALUE);
        }
        h.content.setLayoutParams(contentLp);
        h.thinking.setLayoutParams(thinkLp);
        h.spacer.setLayoutParams(spacerLp);
        h.bubble.setLayoutParams(bubbleLp);

        // Thinking text — v0.6.4: 状态存到 Message，避免 ViewHolder 复用陷阱
        String thinking = msg.thinking == null ? "" : msg.thinking;
        if (thinking.length() > 0 && !msg.isUser()) {
            h.thinkingToggle.setVisibility(View.VISIBLE);
            h.thinking.setVisibility(msg.thinkingExpanded ? View.VISIBLE : View.GONE);
            int tlen = thinking.length();
            // 用 ASCII 符号避免 Android 2.3 老字体缺字形变豆腐块
            String arrow = msg.thinkingExpanded ? "- " : "+ ";
            h.thinkingToggle.setText(arrow + "思考 #1 · "
                + (msg.thinkingExpanded ? "点击收起" : "点击展开")
                + " — " + tlen + " 字");
            h.thinkingToggle.setTextColor(thinkColor);
            h.thinking.setText(thinking);
            // v0.6.4: 不再用 final 局部变量捕获，直接操作 Message
            final Message boundMsg = msg;
            h.thinkingToggle.setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    boundMsg.thinkingExpanded = !boundMsg.thinkingExpanded;
                    notifyDataSetChanged();
                }
            });
        } else {
            h.thinkingToggle.setVisibility(View.GONE);
            h.thinking.setVisibility(View.GONE);
        }

        // Content — Markdown for AI, plain for user/error.
        String content = msg.content == null ? "" : msg.content;
        if (msg.isUser() || msg.error) {
            h.content.setText(content);
        } else {
            SpannableStringBuilder rendered = MarkdownParser.parseCached(content, dark);
            h.content.setText(rendered);
        }

        // v261116-11: 长按菜单（Android 标准上下文菜单）
        // 弹出 AlertDialog 显示：复制 / 重新生成 / 删除
        // 通过 setOnLongClickListener 监听整个 bubble
        final Message boundMsg = msg;
        final int boundPosition = position;
        h.bubble.setOnLongClickListener(new View.OnLongClickListener() {
            @Override
            public boolean onLongClick(View v) {
                showItemMenu(boundMsg, boundPosition);
                return true;
            }
        });

        return convertView;
    }

    // v261116-11: 显示消息项菜单（复制/重新生成/删除）
    private void showItemMenu(final Message msg, final int position) {
        if (context instanceof android.app.Activity) {
            final android.app.Activity activity = (android.app.Activity) context;
            final CharSequence[] items;
            // 用户消息: 复制 + 删除
            // AI 消息: 复制 + 重新生成 + 删除
            if (msg.isUser()) {
                items = new CharSequence[]{"复制", "删除"};
            } else {
                items = new CharSequence[]{"复制", "重新生成", "删除"};
            }
            new android.app.AlertDialog.Builder(activity)
                .setItems(items, new android.content.DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(android.content.DialogInterface d, int which) {
                        String action = items[which].toString();
                        if ("复制".equals(action)) {
                            copyMessage(msg);
                        } else if ("重新生成".equals(action)) {
                            regenerateMessage(msg, position, activity);
                        } else if ("删除".equals(action)) {
                            messages.remove(msg);
                            notifyDataSetChanged();
                            android.widget.Toast.makeText(activity, "已删除", android.widget.Toast.LENGTH_SHORT).show();
                        }
                    }
                })
                .show();
        }
    }

    // v261116-11: 复制消息到剪贴板
    // v0.6.6: minSdk=9 (Android 2.3) 没有 ClipData/ClipboardManager(新)，
    // API 11+ 才有。直接引用会在 2.3 触发 NoClassDefFoundError，而
    // catch(Exception) 抓不到 Error → 崩溃。按 SDK_INT 分支：
    private void copyMessage(Message msg) {
        String text = msg.content == null ? "" : msg.content;
        try {
            if (android.os.Build.VERSION.SDK_INT >= 11) {
                android.content.ClipboardManager clip = (android.content.ClipboardManager)
                    context.getSystemService(android.content.Context.CLIPBOARD_SERVICE);
                android.content.ClipData clipData = android.content.ClipData.newPlainText("AIAnyWhere", text);
                clip.setPrimaryClip(clipData);
            } else {
                // Android 2.3 — 旧 ClipboardManager (android.text.ClipboardManager)
                android.text.ClipboardManager oldClip = (android.text.ClipboardManager)
                    context.getSystemService(android.content.Context.CLIPBOARD_SERVICE);
                oldClip.setText(text);
            }
            android.widget.Toast.makeText(context, "已复制到剪贴板", android.widget.Toast.LENGTH_SHORT).show();
        } catch (Throwable e) {
            // 用 Throwable 兜底，连 NoClassDefFoundError/VerifyError 也不崩
            android.util.Log.w("ChatAdapter", "copy failed: " + e.getMessage());
        }
    }

    // v261116-11: 重新生成 — 删除当前 AI 消息及之后，找上一条 user 消息重发
    private void regenerateMessage(Message msg, int position, android.app.Activity activity) {
        // 删除从 position 开始的所有消息
        while (messages.size() > position) {
            messages.remove(messages.size() - 1);
        }
        notifyDataSetChanged();
        // 找上一条 user 消息
        String lastUserText = "";
        for (int i = messages.size() - 1; i >= 0; i--) {
            if (messages.get(i).isUser()) {
                lastUserText = messages.get(i).content;
                messages.remove(i);
                notifyDataSetChanged();
                break;
            }
        }
        if (lastUserText.length() == 0) {
            android.widget.Toast.makeText(activity, "找不到上一条用户消息", android.widget.Toast.LENGTH_SHORT).show();
            return;
        }
        // 触发 ChatActivity 重新发送
        if (activity instanceof ChatMessageListener) {
            ((ChatMessageListener) activity).onRegenerate(lastUserText);
        }
    }

    // v261116-11: 让 ChatActivity 监听菜单事件（重新生成）
    public interface ChatMessageListener {
        void onRegenerate(String userText);
    }

    private static class Holder {
        LinearLayout root;
        View spacer;
        LinearLayout bubble;
        TextView aiHeader;
        TextView thinkingToggle;  // v261218-HOLO: 思考折叠行
        TextView thinking;
        TextView content;
    }
}
