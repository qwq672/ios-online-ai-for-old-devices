package com.awa.aichat.ui;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.DialogInterface;
import android.content.Intent;
import android.content.SharedPreferences;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.text.Editable;
import android.text.TextWatcher;
import android.view.View;
import android.widget.Button;
import android.widget.EditText;
import android.widget.ListView;
import android.widget.Toast;

import com.awa.aichat.R;
import com.awa.aichat.adapter.ChatAdapter;
import com.awa.aichat.adapter.ChatAdapter.ChatMessageListener;
import com.awa.aichat.model.Message;
import com.awa.aichat.network.NetworkService;
import com.awa.aichat.util.ThemeManager;

import java.util.ArrayList;
import java.util.List;

/**
 * Main chat screen — ListView of messages + input field + send button.
 * Streams AI responses via SSE.
 *
 * v0.2 changes:
 *  - Applies ThemeManager theme in onCreate (light/dark/auto).
 *  - Renders thinking text in the AI bubble (was ignored in v0.1).
 *  - Clear-conversation button (with confirm dialog).
 *  - Settings + Clear buttons moved to a top bar.
 *  - Reads temperature / max_tokens / stream flag from prefs.
 *  - onStopStreaming: sendButton label reverts to "发送" even on cancel.
 *  - onChunk: no longer wraps an empty runOnUiThread around the update
 *    (NetworkService already posts to the main looper).
 */
public class ChatActivity extends Activity implements NetworkService.Listener, ChatAdapter.ChatMessageListener {

    private static final String PREFS = "aichat_prefs";
    private static final String KEY_API_KEY = "api_key";
    private static final String KEY_BASE_URL = "base_url";
    private static final String KEY_MODEL = "model";
    private static final String KEY_SYSTEM_PROMPT = "system_prompt";
    private static final String KEY_TEMPERATURE = "temperature";
    private static final String KEY_MAX_TOKENS = "max_tokens";
    private static final String KEY_STREAM = "stream";

    private ListView listView;
    private EditText inputField;
    private Button sendButton;
    private ChatAdapter adapter;
    private NetworkService networkService;
    private boolean isStreaming = false;

    private SharedPreferences prefs;

    // v261218: 流式刷新节流（真正使用设置里的 streamingInterval，避免每个 SSE
    // 事件都 notifyDataSetChanged 整表重绘；完成/取消时强制收尾刷新）。
    private final Handler uiHandler = new Handler(Looper.getMainLooper());
    private String pendingChunkText;
    private String pendingThinkingText;
    private boolean flushScheduled = false;
    private long lastFlushAt = 0;
    private final Runnable flushRunnable = new Runnable() {
        @Override
        public void run() {
            flushScheduled = false;
            flushNow();
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        ThemeManager.applyTheme(this);
        super.onCreate(savedInstanceState);
        setContentView(R.layout.activity_chat);

        prefs = getSharedPreferences(PREFS, MODE_PRIVATE);

        // Sync the last-applied theme tracker so onResume doesn't see a
        // "change" that didn't happen (and thus loop recreating).
        lastAppliedThemeMode = ThemeManager.getThemeMode(this);

        listView = (ListView) findViewById(R.id.listView);
        inputField = (EditText) findViewById(R.id.inputField);
        sendButton = (Button) findViewById(R.id.sendButton);

        // v261218-HOLO: Holo 风格（4dp 圆角、青蓝渐变），仍兼容 Android 2.3：
        // 仅使用 API 1 的 GradientDrawable / setBackgroundDrawable。
        boolean darkTheme = ThemeManager.isDark(this);
        View composerBar = findViewById(R.id.composerBar);
        if (composerBar != null) {
            composerBar.setBackgroundResource(darkTheme
                ? R.drawable.holo_composer_dark : R.drawable.holo_composer_light);
        }
        inputField.setBackgroundResource(darkTheme
            ? R.drawable.holo_input_dark : R.drawable.holo_input_light);
        inputField.setTextColor(darkTheme ? 0xFFE4EFF5 : 0xFF142026);
        inputField.setHintTextColor(darkTheme ? 0xFF6C8492 : 0xFF7D909B);

        float density = getResources().getDisplayMetrics().density;
        android.graphics.drawable.GradientDrawable sendBg =
            new android.graphics.drawable.GradientDrawable(
                android.graphics.drawable.GradientDrawable.Orientation.TOP_BOTTOM,
                new int[] { 0xFF3CB9E4, 0xFF1C8DB3 });
        sendBg.setCornerRadius(4 * density + 0.5f);
        sendBg.setStroke((int) (1 * density + 0.5f), 0xFF5BC8EC);
        sendButton.setBackgroundDrawable(sendBg);
        sendButton.setTextColor(0xFFFFFFFF);

        adapter = new ChatAdapter(this);
        listView.setAdapter(adapter);

        // Restore conversation across recreate (theme switch / orientation).
        if (savedInstanceState != null) {
            try {
                String[] roles = savedInstanceState.getStringArray("roles");
                String[] contents = savedInstanceState.getStringArray("contents");
                String[] thinkings = savedInstanceState.getStringArray("thinkings");
                boolean[] errors = savedInstanceState.getBooleanArray("errors");
                if (roles != null && contents != null && roles.length == contents.length) {
                    for (int i = 0; i < roles.length; i++) {
                        int r = Integer.parseInt(roles[i]);
                        Message m = new Message(r, contents[i]);
                        if (thinkings != null && i < thinkings.length) m.thinking = thinkings[i];
                        if (errors != null && i < errors.length) m.error = errors[i];
                        adapter.add(m);
                    }
                }
            } catch (Exception e) {
                // v0.3: 防御性 — 恢复失败不崩（NumberFormatException / IndexOutOfBounds
                // 在某些 OEM 2.3 build 上偶发，老设备闪退高发路径之一）
                android.util.Log.w("ChatActivity", "state restore failed: " + e.getMessage());
            }
        }

        networkService = new NetworkService();
        networkService.setListener(this);

        // v0.6.4: 仅当未从 savedInstanceState 恢复时才从磁盘加载（避免双重堆叠）
        if (savedInstanceState == null) {
            loadConversation();
        }

        // Check if API key is set
        String apiKey = prefs.getString(KEY_API_KEY, "");
        if (apiKey == null || apiKey.length() == 0) {
            // First launch — open settings
            startActivity(new Intent(this, SettingsActivity.class));
            Toast.makeText(this, "请先设置 API Key", Toast.LENGTH_LONG).show();
        }

        sendButton.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                if (isStreaming) {
                    // Stop — cancel silently (no error toast).
                    networkService.cancel();
                    isStreaming = false;
                    sendButton.setText("发送");
                    // If the AI bubble still shows "…" or partial text,
                    // leave it as-is (the user can see what was generated).
                    return;
                }
                sendMessage();
            }
        });

        // Settings button
        Button settingsButton = (Button) findViewById(R.id.settingsButton);
        settingsButton.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                startActivity(new Intent(ChatActivity.this, SettingsActivity.class));
            }
        });

        // Clear button
        Button clearButton = (Button) findViewById(R.id.clearButton);
        clearButton.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                if (isStreaming) {
                    Toast.makeText(ChatActivity.this, "请先停止生成", Toast.LENGTH_SHORT).show();
                    return;
                }
                if (adapter.getCount() == 0) return;
                new AlertDialog.Builder(ChatActivity.this)
                    .setTitle("清空对话")
                    .setMessage("确定要清空当前对话吗？")
                    .setPositiveButton("清空", new DialogInterface.OnClickListener() {
                        @Override
                        public void onClick(DialogInterface d, int w) {
                            adapter.clear();
                            Toast.makeText(ChatActivity.this, "已清空", Toast.LENGTH_SHORT).show();
                        }
                    })
                    .setNegativeButton("取消", null)
                    .show();
            }
        });

        // Enable send button only when input has text
        inputField.addTextChangedListener(new TextWatcher() {
            @Override public void beforeTextChanged(CharSequence s, int start, int count, int after) {}
            @Override public void onTextChanged(CharSequence s, int start, int before, int count) {}
            @Override
            public void afterTextChanged(Editable s) {
                // v0.6.6: 流式期间按钮是"停止"，sendMessage() 里的 setText("")
                // 会触发本回调；此时不能禁用，否则用户点不了"停止生成"。
                if (isStreaming) {
                    sendButton.setEnabled(true);
                } else {
                    sendButton.setEnabled(s != null && s.length() > 0);
                }
            }
        });
        sendButton.setEnabled(false);
    }

    private void sendMessage() {
        String text = inputField.getText().toString().trim();
        if (text.length() == 0) return;

        // Add user message
        Message userMsg = new Message(Message.ROLE_USER, text);
        adapter.add(userMsg);

        // Clear input
        inputField.setText("");

        // Add placeholder AI message
        Message aiMsg = new Message(Message.ROLE_ASSISTANT, "…");
        adapter.add(aiMsg);

        // Scroll to bottom
        listView.setSelection(adapter.getCount() - 1);

        // Start streaming
        isStreaming = true;
        sendButton.setText("停止");
        sendButton.setEnabled(true);  // v0.6.6: setText("") 触发的 TextWatcher 可能已禁用它

        String apiKey = prefs.getString(KEY_API_KEY, "");
        String baseURL = prefs.getString(KEY_BASE_URL, "https://api.openai.com/v1");
        String model = prefs.getString(KEY_MODEL, "gpt-3.5-turbo");
        String systemPrompt = prefs.getString(KEY_SYSTEM_PROMPT, "You are a helpful assistant.");
        float temperature = prefs.getFloat(KEY_TEMPERATURE, 0.7f);
        int maxTokens = prefs.getInt(KEY_MAX_TOKENS, 0);
        boolean stream = prefs.getBoolean(KEY_STREAM, true);

        // v0.6: 深度思考 + 联网搜索（从设置读取）
        networkService.enableDeepThinking = prefs.getBoolean("deep_thinking", false);
        networkService.enableWebSearch = prefs.getBoolean("web_search", false);
        networkService.searchKey = prefs.getString("tavily_key", "");
        // v261218: mbedTLS 传输开关（Android 2.3 默认启用，原生不可用时自动回退系统栈）
        networkService.useMbedTLS = com.awa.aichat.network.MbedTLSClient.isEnabled(this);

        // Build message list (exclude the placeholder "…" AI message)
        List<Message> apiMessages = new ArrayList<Message>();
        apiMessages.addAll(adapter.getMessages());
        // Remove the last (placeholder) message
        if (!apiMessages.isEmpty()) {
            apiMessages.remove(apiMessages.size() - 1);
        }

        networkService.streamChat(baseURL, apiKey, model, apiMessages,
                                  systemPrompt, temperature, maxTokens, stream);
    }

    @Override
    public void onChunk(String fullText) {
        pendingChunkText = fullText;
        scheduleUiFlush();
    }

    @Override
    public void onThinking(String thinkingText) {
        pendingThinkingText = thinkingText;
        scheduleUiFlush();
    }

    // v261218: 流式节流相关
    private void scheduleUiFlush() {
        int interval = prefs.getInt("streamingInterval", 300);
        if (interval < 80) interval = 80;
        long elapsed = SystemClock.uptimeMillis() - lastFlushAt;
        long delay = interval - elapsed;
        if (delay <= 0) {
            flushNow();
            return;
        }
        if (!flushScheduled) {
            flushScheduled = true;
            uiHandler.postDelayed(flushRunnable, delay);
        }
    }

    private void flushNow() {
        uiHandler.removeCallbacks(flushRunnable);
        flushScheduled = false;
        lastFlushAt = SystemClock.uptimeMillis();
        boolean updated = false;
        if (pendingThinkingText != null) {
            adapter.updateLastThinking(pendingThinkingText);
            pendingThinkingText = null;
            updated = true;
        }
        if (pendingChunkText != null) {
            adapter.updateLast(pendingChunkText);
            pendingChunkText = null;
            updated = true;
        }
        if (updated && adapter.getCount() > 0) {
            listView.setSelection(adapter.getCount() - 1);
        }
    }

    private void cancelPendingFlush() {
        uiHandler.removeCallbacks(flushRunnable);
        flushScheduled = false;
        pendingChunkText = null;
        pendingThinkingText = null;
    }

    @Override
    public void onFinish(String fullText, String thinking) {
        cancelPendingFlush();
        if (fullText != null && fullText.length() > 0) {
            adapter.updateLast(fullText);
        }
        if (thinking != null && thinking.length() > 0) {
            adapter.updateLastThinking(thinking);
        }
        isStreaming = false;
        sendButton.setText("发送");
        if (fullText == null || fullText.length() == 0) {
            // v0.6.6: 用 markLastError 打 error 标记，避免错误文案进入下一条
            // 请求的历史上下文（getMessages 会跳过 error 消息）。
            adapter.markLastError("[错误] 空回复");
        }
        listView.setSelection(adapter.getCount() - 1);
    }

    @Override
    public void onError(String message) {
        cancelPendingFlush();
        isStreaming = false;
        sendButton.setText("发送");
        String shown = message == null ? "未知错误" : message;
        adapter.markLastError("[错误] " + shown);
        listView.setSelection(adapter.getCount() - 1);
    }

    // v0.6: 工具调用回调（空实现，后续接入卡片显示）
    @Override
    public void onToolCallStarted() {
        // TODO: 显示"正在调用工具..."
    }

    @Override
    public void onToolCallDone(String marker) {
        // TODO: 显示工具调用完成标记
    }

    @Override
    protected void onSaveInstanceState(Bundle outState) {
        super.onSaveInstanceState(outState);
        // Persist the conversation across recreate (theme switch / orientation).
        List<Message> msgs = adapter.getMessages();
        String[] roles = new String[msgs.size()];
        String[] contents = new String[msgs.size()];
        String[] thinkings = new String[msgs.size()];
        boolean[] errors = new boolean[msgs.size()];
        for (int i = 0; i < msgs.size(); i++) {
            Message m = msgs.get(i);
            roles[i] = String.valueOf(m.role);
            contents[i] = m.content == null ? "" : m.content;
            thinkings[i] = m.thinking == null ? "" : m.thinking;
            errors[i] = m.error;
        }
        outState.putStringArray("roles", roles);
        outState.putStringArray("contents", contents);
        outState.putStringArray("thinkings", thinkings);
        outState.putBooleanArray("errors", errors);
    }

    @Override
    protected void onDestroy() {
        super.onDestroy();
        cancelPendingFlush();
        uiHandler.removeCallbacksAndMessages(null);
        networkService.setListener(null);  // v261103-35 fix #12: 释放 Activity 引用
        networkService.cancel();
    }

    @Override
    protected void onResume() {
        super.onResume();
        // If the user changed the theme in settings, recreate this Activity
        // so the new theme applies. We detect a change by comparing the
        // last-applied mode to the current mode.
        int currentMode = ThemeManager.getThemeMode(this);
        if (currentMode != lastAppliedThemeMode) {
            lastAppliedThemeMode = currentMode;
            // recreate() requires API 11; on API 9-10 we just finish+restart.
            recreateCompat();
        }
    }

    private int lastAppliedThemeMode = ThemeManager.THEME_AUTO;

    // v0.6: 会话持久化
    private void loadConversation() {
        String json = prefs.getString("saved_messages", "");
        if (json == null || json.length() == 0) return;
        try {
            org.json.JSONArray arr = new org.json.JSONArray(json);
            for (int i = 0; i < arr.length(); i++) {
                org.json.JSONObject obj = arr.getJSONObject(i);
                int role = obj.getInt("role");
                String content = obj.optString("content", "");
                String thinking = obj.optString("thinking", "");
                boolean error = obj.optBoolean("error", false);
                Message m = new Message(role, content);
                m.thinking = thinking;
                m.error = error;
                adapter.add(m);
            }
            if (adapter.getCount() > 0) {
                listView.setSelection(adapter.getCount() - 1);
            }
        } catch (Exception e) {
            android.util.Log.w("ChatActivity", "load conv failed: " + e.getMessage());
        }
    }

    // v0.6: 保存对话到磁盘
    private void saveConversation() {
        try {
            List<Message> msgs = adapter.getMessages();
            org.json.JSONArray arr = new org.json.JSONArray();
            for (Message m : msgs) {
                org.json.JSONObject obj = new org.json.JSONObject();
                obj.put("role", m.role);
                obj.put("content", m.content == null ? "" : m.content);
                obj.put("thinking", m.thinking == null ? "" : m.thinking);
                obj.put("error", m.error);
                arr.put(obj);
            }
            // v0.6.4: apply() 替代 commit() — 异步落盘，避免主线程同步 I/O 卡顿
            prefs.edit().putString("saved_messages", arr.toString()).apply();
        } catch (Exception e) {
            android.util.Log.w("ChatActivity", "save conv failed: " + e.getMessage());
        }
    }

    @Override
    protected void onStop() {
        super.onStop();
        saveConversation();  // v0.6: 退出时保存
    }

    private void recreateCompat() {
        // recreate() requires API 11 (Honeycomb). Our minSdk is 9, so on
        // Gingerbread we fall back to finish() + startActivity().
        if (android.os.Build.VERSION.SDK_INT >= 11) {
            recreate();
        } else {
            finish();
            startActivity(getIntent());
        }
    }

    // v261116-11: ChatAdapter.ChatMessageListener — 重新生成消息
    // 把传入的 userText 填到输入框，调 sendMessage()
    @Override
    public void onRegenerate(String userText) {
        if (isStreaming) {
            networkService.cancel();
            isStreaming = false;
            sendButton.setText("发送");
        }
        inputField.setText(userText);
        sendMessage();
    }
}
