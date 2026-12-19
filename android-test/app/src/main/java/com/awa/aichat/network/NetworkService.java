package com.awa.aichat.network;

import android.os.Handler;
import android.os.Looper;
import android.util.Log;

import com.awa.aichat.model.Message;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.BufferedReader;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.util.ArrayList;
import java.util.List;

/**
 * NetworkService — SSE streaming chat completions for Android 2.3+.
 *
 * Mirrors the iOS app's approach: manual HttpURLConnection + line-by-line
 * SSE parsing. No OkHttp, no external deps — pure Android SDK.
 *
 * v0.2 fixes:
 *  - cancel() no longer surfaces an "IOException" error to the UI.
 *    The catch block checks `cancelled` and returns silently.
 *  - Non-SSE JSON responses are now handled (some OpenAI-compatible
 *    servers ignore stream=true and return a plain JSON body).
 *  - max_tokens is sent when configured (>0).
 *  - User-Agent header added (some providers reject requests without one).
 *  - OutputStream is NOT closed before getResponseCode() — closing it
 *    on certain Android 2.3 devices caused the request to be sent
 *    with a truncated body. We just flush and let the framework close.
 *  - Fixed-length streaming mode for the request body (avoids buffering
 *    the whole body in memory — important when we later add image upload).
 */
public class NetworkService {

    private static final String TAG = "NetworkService";
    private static final int TIMEOUT = 120000; // 2 min

    // v0.3: Android 2.3 默认只支持 TLS 1.0，OpenAI/Zhipu 等 API 要求 TLS 1.2+。
    // v0.4: 强化 TLS — 自定义 SSLSocketFactory 包装默认 factory，在每个 socket
    // 上强制 setEnabledProtocols(["TLSv1.2", "TLSv1.1", "TLSv1"])。
    // SSLContext.getInstance("TLSv1.2") 在某些 2.3 OEM build 上静默失败
    // （返回不支持 TLS 1.2 的实现），自定义 factory 确保协议列表正确传递。
    static {
        try {
            javax.net.ssl.SSLContext sc = javax.net.ssl.SSLContext.getInstance("TLS");
            sc.init(null, null, null);
            javax.net.ssl.HttpsURLConnection.setDefaultSSLSocketFactory(
                new TLSSocketFactory(sc.getSocketFactory()));
            Log.i(TAG, "TLS 1.2 enforced via custom socket factory");
        } catch (Exception e) {
            Log.w(TAG, "TLS init failed: " + e.getMessage());
        }
    }

    public interface Listener {
        void onChunk(String fullText);
        void onThinking(String thinkingText);
        void onFinish(String fullText, String thinking);
        void onError(String message);
        void onToolCallStarted();  // v0.6: 工具调用开始
        void onToolCallDone(String marker);  // v0.6: 工具调用完成标记
    }

    private Listener listener;
    private volatile boolean cancelled = false;
    private volatile HttpURLConnection connection;
    private Thread streamThread;
    // v0.6.6: 请求代次 —— 每次 streamChat/cancel 递增。旧线程残留的回调
    // 和 finally 通过比对代次跳过，避免 cancel 后立即重发时串话/提前结束。
    private volatile int generation = 0;

    // v0.6: 功能开关
    public boolean enableDeepThinking = false;
    public boolean enableWebSearch = false;
    public String searchKey = "";  // Tavily API key
    // v261218: mbedTLS 传输开关（HTTPS 请求时生效；native 不可用自动回退系统栈）
    public boolean useMbedTLS = false;
    private volatile MbedTLSClient mbedClient;

    // Accumulated text + thinking
    private final StringBuilder accumulated = new StringBuilder();
    private final StringBuilder thinkingAccumulated = new StringBuilder();

    public void setListener(Listener l) { this.listener = l; }

    public void streamChat(final String baseURL, final String apiKey,
                           final String model, final List<Message> messages,
                           final String systemPrompt, final float temperature,
                           final int maxTokens, final boolean stream) {
        cancelled = false;
        final int myGen = ++generation;  // v0.6.6: 新代次，作废旧线程回调
        accumulated.setLength(0);
        thinkingAccumulated.setLength(0);

        final List<Message> msgsCopy = new ArrayList<Message>(messages);
        final String sysCopy = systemPrompt;

        streamThread = new Thread(new Runnable() {
            @Override
            public void run() {
                try {
                    doStream(baseURL, apiKey, model, msgsCopy, sysCopy,
                             temperature, maxTokens, stream, myGen);
                } catch (Exception e) {
                    // v0.6.6: 若本线程已过期（用户取消后立即重发新请求），
                    // 吞掉异常且不回调 —— 否则旧线程会串话/误报错误。
                    if (myGen != generation || cancelled) return;
                    Log.e(TAG, "stream error", e);
                    notifyError(friendlyError(e), myGen);
                } finally {
                    // v0.6.6: 只清理"自己这一代"的连接 —— 旧线程 finally 若
                    // 误清新请求的连接，会导致提前结束/串话。
                    if (myGen == generation && connection != null) {
                        try { connection.disconnect(); } catch (Exception ignored) {}
                        connection = null;
                    }
                }
            }
        }, "AIChat-Stream");
        streamThread.start();
    }

    /** Convenience overload — defaults maxTokens=0 (don't send), stream=true. */
    public void streamChat(String baseURL, String apiKey,
                           String model, List<Message> messages,
                           String systemPrompt, float temperature) {
        streamChat(baseURL, apiKey, model, messages, systemPrompt,
                   temperature, 0, true);
    }

    public void cancel() {
        cancelled = true;
        generation++;  // v0.6.6: 作废旧线程所有待执行回调 + finally
        if (connection != null) {
            try { connection.disconnect(); } catch (Exception ignored) {}
        }
        MbedTLSClient c = mbedClient;
        if (c != null) {
            try { c.cancel(); } catch (Exception ignored) {}
        }
    }

    private void doStream(String baseURL, String apiKey, String model,
                          List<Message> messages, String systemPrompt,
                          float temperature, int maxTokens, boolean stream,
                          final int myGen)
            throws Exception {

        // Build endpoint URL
        String endpoint = baseURL;
        if (endpoint == null || endpoint.length() == 0) {
            throw new IllegalArgumentException("baseURL is empty");
        }
        if (endpoint.endsWith("/")) endpoint = endpoint.substring(0, endpoint.length() - 1);
        if (endpoint.endsWith("/v1")) {
            endpoint += "/chat/completions";
        } else if (!endpoint.endsWith("/chat/completions")) {
            endpoint += "/v1/chat/completions";
        }

        // Build messages JSON array
        JSONArray msgsArr = new JSONArray();
        if (systemPrompt != null && systemPrompt.length() > 0) {
            msgsArr.put(new JSONObject().put("role", "system").put("content", systemPrompt));
        }
        for (Message m : messages) {
            // Skip the placeholder "…" assistant message — it has no real content yet.
            if (m.isAssistant() && (m.content == null || m.content.length() == 0 || m.content.equals("…"))) {
                continue;
            }
            msgsArr.put(new JSONObject().put("role", m.roleName()).put("content", m.content));
        }

        // Build request body
        JSONObject body = new JSONObject();
        body.put("model", model);
        body.put("messages", msgsArr);
        body.put("stream", stream);
        body.put("temperature", (double) temperature);
        if (maxTokens > 0) {
            body.put("max_tokens", maxTokens);
        }

        // v0.6.6: 深度思考 — 显式开关，关闭时必须发 disabled。
        // 旧实现关闭时什么都不发，DeepSeek-Reasoner / GLM-4.5+ 等默认思考的
        // 模型照样输出 reasoning，开关形同虚设。开启时不再附带
        // reasoning_effort:"high"（部分非推理 API 会因此报错），只发 thinking。
        if (enableDeepThinking) {
            body.put("thinking", new JSONObject().put("type", "enabled"));
        } else {
            body.put("thinking", new JSONObject().put("type", "disabled"));
        }

        // v0.6: 联网搜索 — 发送 tools 数组（如果有搜索 key）
        if (enableWebSearch && searchKey != null && searchKey.length() > 0) {
            JSONArray tools = new JSONArray();
            tools.put(new JSONObject()
                .put("type", "function")
                .put("function", new JSONObject()
                    .put("name", "tavily_search")
                    .put("description", "Search the web for current information.")
                    .put("parameters", new JSONObject()
                        .put("type", "object")
                        .put("properties", new JSONObject()
                            .put("query", new JSONObject().put("type", "string").put("description", "Search query"))
                        )
                        .put("required", new JSONArray().put("query"))
                    )
                )
            );
            body.put("tools", tools);
            body.put("tool_choice", "auto");
        }

        String bodyStr = body.toString();
        byte[] bodyBytes = bodyStr.getBytes("UTF-8");

        URL url = new URL(endpoint);
        // v261218: HTTPS 且启用 mbedTLS（Android 2.3 无 TLS 1.2）时走自带 TLS 栈；
        // HTTP 或开关关闭/native 不可用时继续用系统 HttpURLConnection。
        if ("https".equalsIgnoreCase(url.getProtocol())
                && useMbedTLS && MbedTLSClient.hasMbedTLS()) {
            doStreamViaMbedTls(url, bodyBytes, stream, apiKey, myGen);
            return;
        }

        // Create connection
        connection = (HttpURLConnection) url.openConnection();
        connection.setRequestMethod("POST");
        connection.setRequestProperty("Content-Type", "application/json");
        connection.setRequestProperty("Accept", "text/event-stream");
        // v0.2: some providers reject requests without a User-Agent.
        connection.setRequestProperty("User-Agent", "AIAnyWhere/0.2 Android");
        if (apiKey != null && apiKey.length() > 0) {
            connection.setRequestProperty("Authorization", "Bearer " + apiKey);
        }
        connection.setConnectTimeout(TIMEOUT);
        connection.setReadTimeout(TIMEOUT);
        connection.setDoOutput(true);
        // v0.2: fixed-length streaming mode — we already know the body
        // size. This avoids buffering the whole body in memory and lets
        // the framework write it directly to the socket.
        connection.setFixedLengthStreamingMode(bodyBytes.length);

        // Write body — do NOT close the OutputStream before reading the
        // response; on Android 2.3 some OEM builds will send a truncated
        // body if you close too early. Flush is enough.
        OutputStream os = connection.getOutputStream();
        os.write(bodyBytes);
        os.flush();

        int code = connection.getResponseCode();
        if (code < 200 || code >= 300) {
            String errBody = readStream(connection.getErrorStream());
            notifyError("HTTP " + code + ": " + truncate(errBody, 500), myGen);
            return;
        }

        // Peek at content type — if it's JSON (not event-stream), the
        // server ignored stream=true and returned a plain JSON body.
        String contentType = connection.getContentType();
        boolean isSSE = contentType != null && contentType.toLowerCase().contains("event-stream");

        if (!isSSE || !stream) {
            // Plain JSON response — parse the whole body.
            String respBody = readStream(connection.getInputStream());
            parseNonStreamJson(respBody, myGen);
            if (cancelled) return;
            notifyFinish(accumulated.toString(), thinkingAccumulated.toString(), myGen);
            return;
        }

        // Read SSE stream
        InputStream is = connection.getInputStream();
        BufferedReader reader = new BufferedReader(new InputStreamReader(is, "UTF-8"));
        String line;
        boolean sawAnyData = false;

        while (!cancelled && (line = reader.readLine()) != null) {
            line = line.trim();
            if (line.length() == 0) continue;
            if (!line.startsWith("data:")) continue;

            String payload = line.substring(5).trim();
            if (payload.equals("[DONE]")) {
                sawAnyData = true;
                break;
            }
            if (payload.length() == 0) continue;

            try {
                sawAnyData = true;
                JSONObject obj = new JSONObject(payload);
                JSONArray choices = obj.optJSONArray("choices");
                if (choices == null || choices.length() == 0) continue;

                JSONObject choice = choices.getJSONObject(0);
                JSONObject delta = choice.optJSONObject("delta");
                // Some servers send "message" instead of "delta" (non-stream
                // shape sneaking through). Be defensive.
                if (delta == null) delta = choice.optJSONObject("message");

                if (delta != null) {
                    // Content — v0.3: Android org.json optString(key, "") 在
                    // JSON 值为 null 时返回字符串 "null"（不是 fallback ""），
                    // 导致截图里出现的 "nullnullnull…" — 用 safeStr 过滤。
                    String content = safeStr(delta, "content");
                    if (content.length() > 0) {
                        accumulated.append(content);
                        notifyChunk(accumulated.toString(), myGen);
                    }

                    // Reasoning / thinking — try every known field name.
                    String reasoning = safeStr(delta, "reasoning_content");
                    if (reasoning.length() == 0) {
                        reasoning = safeStr(delta, "reasoning");
                    }
                    if (reasoning.length() == 0) {
                        reasoning = safeStr(delta, "thinking");
                    }
                    if (reasoning.length() > 0) {
                        thinkingAccumulated.append(reasoning);
                        notifyThinking(thinkingAccumulated.toString(), myGen);
                    }
                }

                // Finish_reason check — if present, we're done with this choice.
                String finishReason = choice.optString("finish_reason", "");
                if (finishReason != null && finishReason.length() > 0 && !finishReason.equals("null")) {
                    // Don't break — there might still be content in this
                    // chunk. Just remember we saw it.
                }
            } catch (Exception e) {
                // Ignore malformed chunks
                Log.w(TAG, "parse error: " + e.getMessage());
            }
        }

        try { reader.close(); } catch (Exception ignored) {}
        try { is.close(); } catch (Exception ignored) {}

        if (cancelled) return;

        // v0.2: if we never saw an SSE data line but the connection
        // succeeded, the server probably returned plain JSON despite
        // stream=true. Try parsing the accumulated raw text as a
        // fallback. (We can't re-read the stream — it's consumed.)
        if (!sawAnyData && accumulated.length() == 0) {
            // Best we can do is report empty — the stream produced no
            // parseable SSE events. The user will see "⚠️ 空回复".
            Log.w(TAG, "SSE stream produced no data lines");
        }

        notifyFinish(accumulated.toString(), thinkingAccumulated.toString(), myGen);
    }

    /** Parse a non-streaming JSON chat completion response. */
    private void parseNonStreamJson(String respBody, int myGen) {
        if (respBody == null || respBody.length() == 0) return;
        try {
            JSONObject obj = new JSONObject(respBody);
            JSONArray choices = obj.optJSONArray("choices");
            if (choices == null || choices.length() == 0) return;
            JSONObject choice = choices.getJSONObject(0);
            JSONObject message = choice.optJSONObject("message");
            if (message == null) return;

            // v0.3: safeStr 过滤 JSON null → "null" 字符串 bug
            String content = safeStr(message, "content");
            if (content.length() > 0) {
                accumulated.append(content);
                notifyChunk(accumulated.toString(), myGen);
            }

            String reasoning = safeStr(message, "reasoning_content");
            if (reasoning.length() == 0) {
                reasoning = safeStr(message, "reasoning");
            }
            if (reasoning.length() == 0) {
                reasoning = safeStr(message, "thinking");
            }
            if (reasoning.length() > 0) {
                thinkingAccumulated.append(reasoning);
                notifyThinking(thinkingAccumulated.toString(), myGen);
            }
        } catch (Exception e) {
            Log.w(TAG, "non-stream parse error: " + e.getMessage());
        }
    }

    private String readStream(InputStream is) {
        if (is == null) return "";
        try {
            BufferedReader r = new BufferedReader(new InputStreamReader(is, "UTF-8"));
            StringBuilder sb = new StringBuilder();
            String line;
            while ((line = r.readLine()) != null) {
                sb.append(line).append("\n");
            }
            r.close();
            return sb.toString();
        } catch (Exception e) {
            return "";
        }
    }

    private static String truncate(String s, int max) {
        if (s == null) return "";
        return s.length() <= max ? s : s.substring(0, max) + "…";
    }

    /**
     * v0.3: 把底层网络异常翻译成用户能看懂的中文消息。
     * Android 2.3 老设备用户看到 'UnknownHostException: xxx' 会懵，
     * 而且 ⚠️ emoji 在 2.3 显示成方块（无 emoji 字体）。
     * 这里分类常见异常 → 友好中文 + 原始信息（截断）。
     */
    private static String friendlyError(Exception e) {
        if (e == null) return "未知错误";
        String cls = e.getClass().getSimpleName();
        String msg = e.getMessage();
        if (e instanceof java.net.UnknownHostException) {
            return "无法连接服务器：DNS 解析失败（" + truncate(msg, 60) + "）— 请检查网络或 base URL";
        }
        if (e instanceof java.net.SocketTimeoutException) {
            return "连接超时：服务器未响应（" + truncate(msg, 60) + "）";
        }
        if (e instanceof java.net.ConnectException) {
            return "连接被拒绝（" + truncate(msg, 60) + "）— 服务器可能不可达或端口错误";
        }
        if (e instanceof javax.net.ssl.SSLException
            || (msg != null && msg.contains("SSL"))) {
            return "SSL/TLS 握手失败（" + truncate(msg, 60) + "）— 设备可能不支持 TLS 1.2";
        }
        if (e instanceof java.io.IOException) {
            return "网络 IO 错误（" + truncate(msg, 60) + "）";
        }
        return cls + ": " + truncate(msg, 80);
    }

    /**
     * v0.3: 安全读 String 字段。
     * Android org.json 的 optString(key, fallback) 在 key 对应 JSON null 时
     * 返回字符串 "null"（不是 fallback）— 因为 JSON.toString(JSONObject.NULL)
     * 返回 String.valueOf(JSONObject.NULL) = "null"。这导致 SSE delta 里
     * "content": null / "reasoning_content": null 被转成 "null" 字符串
     * append 进累积文本，UI 显示 "nullnullnull…" 和 "💭 null嗯…"。
     *
     * 此 helper 同时处理：key 不存在、JSON null、字符串 "null" 三种情况。
     */
    private static String safeStr(JSONObject obj, String key) {
        if (obj == null) return "";
        if (obj.isNull(key)) return "";  // 显式 JSON null 或 key 不存在
        String s = obj.optString(key, "");
        if (s == null || s.length() == 0 || "null".equals(s)) return "";
        return s;
    }

    // --- Listener notifications (on main thread) ---

    private final Handler mainHandler = new Handler(Looper.getMainLooper());

    // v261219-PERF: chunk/思考通知在源头合并。旧实现每个 SSE delta 都 new
    // 一个 Runnable post 到主线程——而 ChatActivity 的 flush 本来就节流
    // （默认 300ms），中间态 Runnable 全部白跑：高频对象分配 + 主线程
    // 反复唤醒，在单核 2.3 设备上是流式期间的主要能耗来源。
    // onChunk 语义是「至今全文」，listener 只取最新值，因此主线程只保留
    // 最近一次待派发内容即可，中间 chunk 安全丢弃。
    private final Object chunkLock = new Object();
    private String pendingChunkText = null;
    private String pendingThinkText = null;
    private int pendingChunkGen = 0;
    private boolean chunkFlushPosted = false;

    private final Runnable chunkFlusher = new Runnable() {
        @Override public void run() {
            final String c, t; final int g;
            synchronized (chunkLock) {
                c = pendingChunkText;
                t = pendingThinkText;
                g = pendingChunkGen;
                pendingChunkText = null;
                pendingThinkText = null;
                chunkFlushPosted = false;
            }
            if (g != generation) return;  // v0.6.6: 丢弃过期回调
            if (listener == null) return;
            if (t != null) listener.onThinking(t);
            if (c != null) listener.onChunk(c);
        }
    };

    private void notifyChunk(final String text, final int gen) {
        synchronized (chunkLock) {
            pendingChunkText = text;
            pendingChunkGen = gen;
            if (chunkFlushPosted) return;
            chunkFlushPosted = true;
        }
        mainHandler.post(chunkFlusher);
    }

    private void notifyThinking(final String text, final int gen) {
        synchronized (chunkLock) {
            pendingThinkText = text;
            pendingChunkGen = gen;
            if (chunkFlushPosted) return;
            chunkFlushPosted = true;
        }
        mainHandler.post(chunkFlusher);
    }

    // 完成/出错前清掉尚未派发的流式中间态，避免旧 chunk 在 onFinish
    // 之后到达、把最终文本回退成中间快照。
    private void clearPendingChunks() {
        synchronized (chunkLock) {
            pendingChunkText = null;
            pendingThinkText = null;
        }
    }

    private void notifyFinish(final String text, final String thinking, final int gen) {
        clearPendingChunks();  // v261219-PERF: 防旧 chunk 覆盖最终文本
        mainHandler.post(new Runnable() {
            @Override public void run() {
                if (gen != generation) return;
                if (listener != null) listener.onFinish(text, thinking);
            }
        });
    }

    private void notifyError(final String msg, final int gen) {
        clearPendingChunks();  // v261219-PERF: 同上
        mainHandler.post(new Runnable() {
            @Override public void run() {
                if (gen != generation) return;
                if (listener != null) listener.onError(msg);
            }
        });
    }

    /**
     * v261218: mbedTLS HTTPS 传输（SSE 流式 / 非流式 JSON 均支持）。
     * 手写 HTTP/1.1 请求 + 读响应头 + chunked 解码 + 按行读 SSE，
     * 对应 iOS 的 MbedTLSHTTPClient 思路；仅用 mbedTLS（不依赖系统 TLS）。
     */
    private void doStreamViaMbedTls(URL url, byte[] bodyBytes, boolean stream,
                                    String apiKey, final int myGen) throws Exception {
        String host = url.getHost();
        int port = url.getPort() > 0 ? url.getPort()
            : ("https".equalsIgnoreCase(url.getProtocol()) ? 443 : 80);
        String path = url.getFile();
        if (path == null || path.length() == 0) path = "/";
        String hostHeader = (port == 443) ? host : (host + ":" + port);

        StringBuilder req = new StringBuilder();
        req.append("POST ").append(path).append(" HTTP/1.1\r\n");
        req.append("Host: ").append(hostHeader).append("\r\n");
        req.append("Content-Type: application/json\r\n");
        req.append("Accept: text/event-stream\r\n");
        req.append("User-Agent: AIAnyWhere/0.2 Android\r\n");
        if (apiKey != null && apiKey.length() > 0) {
            req.append("Authorization: Bearer ").append(apiKey).append("\r\n");
        }
        req.append("Content-Length: ").append(bodyBytes.length).append("\r\n");
        req.append("Connection: close\r\n\r\n");
        byte[] headBytes = req.toString().getBytes("UTF-8");

        MbedTLSClient client = new MbedTLSClient();
        mbedClient = client;
        try {
            if (!client.connect(host, port)) {
                if (cancelled || myGen != generation) return;
                throw new IOException("mbedTLS TLS 连接失败");
            }
            if (client.write(headBytes) < 0 || client.write(bodyBytes) < 0) {
                if (cancelled || myGen != generation) return;
                throw new IOException("mbedTLS 写入请求失败");
            }

            MbedTlsHttpReader reader = new MbedTlsHttpReader(client);
            if (!reader.readHeaders()) {
                throw new IOException("mbedTLS HTTP 响应头不完整");
            }
            if (reader.statusCode < 200 || reader.statusCode >= 300) {
                String errBody = reader.readAllBody(65536);
                if (myGen == generation && !cancelled) {
                    notifyError("HTTP " + reader.statusCode + ": " + truncate(errBody, 500), myGen);
                }
                return;
            }

            boolean isSSE = reader.contentType != null
                && reader.contentType.toLowerCase().contains("event-stream");
            if (!isSSE || !stream) {
                String respBody = reader.readAllBody(512 * 1024);
                if (cancelled || myGen != generation) return;
                parseNonStreamJson(respBody, myGen);
                if (cancelled || myGen != generation) return;
                notifyFinish(accumulated.toString(), thinkingAccumulated.toString(), myGen);
                return;
            }

            // 读 SSE 流（和系统 HttpURLConnection 路径保持同一套解析/回调逻辑）
            String line;
            while (!cancelled && myGen == generation
                    && (line = reader.readLine()) != null) {
                line = line.trim();
                if (line.length() == 0) continue;
                if (!line.startsWith("data:")) continue;
                String payload = line.substring(5).trim();
                if (payload.equals("[DONE]")) break;
                if (payload.length() == 0) continue;
                try {
                    JSONObject obj = new JSONObject(payload);
                    JSONArray choices = obj.optJSONArray("choices");
                    if (choices == null || choices.length() == 0) continue;
                    JSONObject choice = choices.getJSONObject(0);
                    JSONObject delta = choice.optJSONObject("delta");
                    if (delta == null) delta = choice.optJSONObject("message");
                    if (delta != null) {
                        String content = safeStr(delta, "content");
                        if (content.length() > 0) {
                            accumulated.append(content);
                            notifyChunk(accumulated.toString(), myGen);
                        }
                        String reasoning = safeStr(delta, "reasoning_content");
                        if (reasoning.length() == 0) reasoning = safeStr(delta, "reasoning");
                        if (reasoning.length() == 0) reasoning = safeStr(delta, "thinking");
                        if (reasoning.length() > 0) {
                            thinkingAccumulated.append(reasoning);
                            notifyThinking(thinkingAccumulated.toString(), myGen);
                        }
                    }
                } catch (Exception e) {
                    Log.w(TAG, "mbedTLS SSE parse error: " + e.getMessage());
                }
            }
            if (cancelled || myGen != generation) return;
            notifyFinish(accumulated.toString(), thinkingAccumulated.toString(), myGen);
        } finally {
            if (mbedClient == client) mbedClient = null;
            try { client.close(); } catch (Exception ignored) {}
        }
    }

    /**
     * v261218: mbedTLS 上的最小 HTTP/1.1 响应读取器：
     * 读状态行/响应头，按 Content-Length 或 chunked 解码读 body，支持按行读取 SSE。
     */
    private static class MbedTlsHttpReader {
        private final MbedTLSClient client;
        private final byte[] rx = new byte[4096];
        private int rxPos = 0;
        private int rxLen = 0;
        int statusCode = 0;
        String contentType = "";
        private boolean chunked = false;
        private int contentLength = -1;
        private int bodyRead = 0;
        private boolean bodyEof = false;
        private int chunkRemaining = 0;
        private int chunkState = 0; // 0=chunk 长度行, 1=数据, 2=CRLF, 3=结束

        MbedTlsHttpReader(MbedTLSClient c) { client = c; }

        private int rawByte() throws IOException {
            if (rxPos >= rxLen) {
                int n = client.read(rx);
                if (n < 0) throw new IOException("mbedTLS 读取失败(" + n + ")");
                if (n == 0) return -1;
                rxPos = 0;
                rxLen = n;
            }
            return rx[rxPos++] & 0xFF;
        }

        private String rawLine() throws IOException {
            ByteArrayOutputStream buf = new ByteArrayOutputStream();
            int b = -1;
            boolean any = false;
            while ((b = rawByte()) >= 0) {
                any = true;
                if (b == '\n') break;
                if (b != '\r') buf.write(b);
            }
            if (!any && b < 0) return null;
            return buf.toString("UTF-8");
        }

        boolean readHeaders() throws IOException {
            String status = rawLine();
            if (status == null) return false;
            String[] parts = status.split(" ");
            if (parts.length < 2) return false;
            try {
                statusCode = Integer.parseInt(parts[1]);
            } catch (Exception e) {
                return false;
            }
            String line;
            while ((line = rawLine()) != null && line.length() > 0) {
                int idx = line.indexOf(':');
                if (idx <= 0) continue;
                String k = line.substring(0, idx).trim().toLowerCase();
                String v = line.substring(idx + 1).trim();
                if ("transfer-encoding".equals(k)
                        && v.toLowerCase().contains("chunked")) {
                    chunked = true;
                } else if ("content-length".equals(k)) {
                    try { contentLength = Integer.parseInt(v.trim()); }
                    catch (Exception ignored) {}
                } else if ("content-type".equals(k)) {
                    contentType = v;
                }
            }
            return true;
        }

        private int readBodyByte() throws IOException {
            if (!chunked) {
                if (bodyEof) return -1;
                if (contentLength >= 0 && bodyRead >= contentLength) {
                    bodyEof = true;
                    return -1;
                }
                int b = rawByte();
                if (b < 0) {
                    bodyEof = true;
                    return -1;
                }
                bodyRead++;
                return b;
            }
            while (true) {
                if (chunkState == 3) return -1;
                if (chunkState == 0) {
                    String szLine = rawLine();
                    if (szLine == null) return -1;
                    int semi = szLine.indexOf(';');
                    if (semi >= 0) szLine = szLine.substring(0, semi);
                    szLine = szLine.trim();
                    if (szLine.length() == 0) continue;
                    int size;
                    try {
                        size = Integer.parseInt(szLine, 16);
                    } catch (Exception e) {
                        throw new IOException("chunk size parse error: " + szLine);
                    }
                    if (size <= 0) {
                        String tr;
                        while ((tr = rawLine()) != null && tr.length() > 0) {}
                        chunkState = 3;
                        return -1;
                    }
                    chunkRemaining = size;
                    chunkState = 1;
                } else if (chunkState == 1) {
                    if (chunkRemaining <= 0) {
                        chunkState = 2;
                        continue;
                    }
                    int b = rawByte();
                    if (b < 0) return -1;
                    chunkRemaining--;
                    return b;
                } else if (chunkState == 2) {
                    int b = rawByte();
                    if (b == '\r') rawByte();
                    chunkState = 0;
                }
            }
        }

        String readLine() throws IOException {
            ByteArrayOutputStream buf = new ByteArrayOutputStream();
            int b = -1;
            boolean any = false;
            while ((b = readBodyByte()) >= 0) {
                any = true;
                if (b == '\n') break;
                if (b != '\r') buf.write(b);
            }
            if (!any && b < 0) return null;
            return buf.toString("UTF-8");
        }

        String readAllBody(int max) throws IOException {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            int b;
            while ((b = readBodyByte()) >= 0) {
                if (out.size() >= max) break;
                out.write(b);
            }
            return out.toString("UTF-8");
        }
    }

    /**
     * v0.4: 包装默认 SSLSocketFactory，强制启用 TLS 1.2/1.1/1.0。
     * Android 2.3 默认只启用 TLS 1.0，某些 OEM build 即使 SSLContext.getInstance("TLS")
     * 也不自动启用 TLS 1.2。这个 factory 在每个 socket 创建后强制 setEnabledProtocols。
     * Conscrypt/ProviderInstaller 不支持 Android 2.3（minSdk=21），这是 2.3 的最佳方案。
     */
    private static class TLSSocketFactory extends javax.net.ssl.SSLSocketFactory {
        private final javax.net.ssl.SSLSocketFactory delegate;
        private final String[] protocols = {"TLSv1.2", "TLSv1.1", "TLSv1"};

        TLSSocketFactory(javax.net.ssl.SSLSocketFactory delegate) {
            this.delegate = delegate;
        }

        private java.net.Socket patch(java.net.Socket s) {
            if (s instanceof javax.net.ssl.SSLSocket) {
                javax.net.ssl.SSLSocket ssl = (javax.net.ssl.SSLSocket) s;
                try {
                    // v261112-2: 只设设备支持的协议（交集）
                    // 原来直接设 ["TLSv1.2","TLSv1.1","TLSv1"]，如果设备不支持
                    // TLSv1.1 会抛 IllegalArgumentException → catch 后保留默认
                    // → TLS 1.2 也没启用。改成交集确保 TLS 1.2 被启用。
                    java.util.List<String> supported = java.util.Arrays.asList(ssl.getSupportedProtocols());
                    java.util.List<String> desired = new java.util.ArrayList<String>();
                    for (String p : protocols) {
                        if (supported.contains(p)) desired.add(p);
                    }
                    if (!desired.isEmpty()) {
                        ssl.setEnabledProtocols(desired.toArray(new String[0]));
                    }
                } catch (IllegalArgumentException e) {
                    Log.w(TAG, "TLS protocol set failed: " + e.getMessage());
                }
            }
            return s;
        }

        @Override
        public String[] getDefaultCipherSuites() { return delegate.getDefaultCipherSuites(); }

        @Override
        public String[] getSupportedCipherSuites() { return delegate.getSupportedCipherSuites(); }

        @Override
        public java.net.Socket createSocket(java.net.Socket s, String host, int port, boolean autoClose) throws java.io.IOException {
            return patch(delegate.createSocket(s, host, port, autoClose));
        }

        @Override
        public java.net.Socket createSocket(String host, int port) throws java.io.IOException {
            return patch(delegate.createSocket(host, port));
        }

        @Override
        public java.net.Socket createSocket(String host, int port, java.net.InetAddress localHost, int localPort) throws java.io.IOException {
            return patch(delegate.createSocket(host, port, localHost, localPort));
        }

        @Override
        public java.net.Socket createSocket(java.net.InetAddress host, int port) throws java.io.IOException {
            return patch(delegate.createSocket(host, port));
        }

        @Override
        public java.net.Socket createSocket(java.net.InetAddress address, int port, java.net.InetAddress localAddress, int localPort) throws java.io.IOException {
            return patch(delegate.createSocket(address, port, localAddress, localPort));
        }
    }
}
