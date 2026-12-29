// Standalone C++17 CDP benchmark driving Tandem's EXACT Sources/CTandemFast/cdp_ws.cpp
// against an isolated --headless=new Chrome worker (zero focus steals!).
#include "CTandemFast.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include <string>
#include <vector>

static double now_ms() {
    using clock = std::chrono::steady_clock;
    return std::chrono::duration<double, std::milli>(clock::now().time_since_epoch()).count();
}

static double pct(std::vector<double> v, double p) {
    if (v.empty()) return 0.0;
    std::sort(v.begin(), v.end());
    size_t idx = (size_t)std::llround((p / 100.0) * (double)(v.size() - 1));
    if (idx >= v.size()) idx = v.size() - 1;
    return v[idx];
}

static int g_next_id = 1;

static std::string cdp_call(void *ws, const std::string &method, const std::string &params_json, double *out_bytes = nullptr) {
    int id = g_next_id++;
    std::string req = "{\"id\":" + std::to_string(id) + ",\"method\":\"" + method + "\",\"params\":" + params_json + "}";
    if (tandem_cdp_ws_send_text(ws, req.data(), req.size(), 5000) != 0) {
        return "";
    }
    std::string target_id_str = "\"id\":" + std::to_string(id);
    double deadline = now_ms() + 10000.0;
    while (now_ms() < deadline) {
        char *txt = nullptr;
        size_t len = 0;
        int closed = 0;
        int rc = tandem_cdp_ws_recv_text(ws, 2000, &txt, &len, &closed);
        if (rc == 1) continue;
        if (rc != 0 || closed) {
            if (txt) tandem_fast_free(txt);
            return "";
        }
        std::string msg(txt, len);
        tandem_fast_free(txt);
        if (msg.find(target_id_str) != std::string::npos && msg.find("\"method\"") == std::string::npos) {
            if (out_bytes) *out_bytes = (double)len;
            return msg;
        }
        // Also handle messages where id appears later or with space
        if (msg.find("\"id\": " + std::to_string(id)) != std::string::npos && msg.find("\"method\"") == std::string::npos) {
            if (out_bytes) *out_bytes = (double)len;
            return msg;
        }
    }
    return "";
}

int main(int argc, char **argv) {
    if (argc < 4) {
        fprintf(stderr, "usage: %s <port> <ws_path> <label> [iters]\n", argv[0]);
        return 2;
    }
    int port = atoi(argv[1]);
    const char *ws_path = argv[2];
    const char *label = argv[3];
    int iters = argc >= 5 ? atoi(argv[4]) : 50;

    void *ws = nullptr;
    char *err = nullptr;
    double t_open = now_ms();
    int rc = tandem_cdp_ws_open("127.0.0.1", port, ws_path, 3000, &ws, &err);
    double open_ms = now_ms() - t_open;
    if (rc != 0 || !ws) {
        fprintf(stderr, "cdp_ws_open failed rc=%d err=%s\n", rc, err ? err : "?");
        if (err) tandem_fast_free(err);
        return 1;
    }

    cdp_call(ws, "Runtime.enable", "{}");
    cdp_call(ws, "Network.enable", "{}");
    cdp_call(ws, "Page.enable", "{}");

    // Preload script test
    std::string preload = cdp_call(ws, "Page.addScriptToEvaluateOnNewDocument", "{\"source\":\"globalThis.__tandemReady=true;\"}");

    // Warmup
    cdp_call(ws, "Runtime.evaluate", "{\"expression\":\"1+1\",\"returnByValue\":true}");

    // 1. Runtime.evaluate (fast roundtrip)
    std::vector<double> eval_ms;
    for (int i = 0; i < iters; i++) {
        double t0 = now_ms();
        std::string r = cdp_call(ws, "Runtime.evaluate", "{\"expression\":\"JSON.stringify({ok:true,n:document.querySelectorAll('a').length,t:document.title.length})\",\"returnByValue\":true}");
        eval_ms.push_back(now_ms() - t0);
        if (r.empty()) { fprintf(stderr, "eval failed at %d\n", i); break; }
    }

    // 2. Accessibility.getFullAXTree
    std::vector<double> ax_ms;
    double ax_bytes = 0;
    for (int i = 0; i < std::min(iters, 20); i++) {
        double b = 0;
        double t0 = now_ms();
        std::string r = cdp_call(ws, "Accessibility.getFullAXTree", "{}", &b);
        ax_ms.push_back(now_ms() - t0);
        if (b > 0) ax_bytes = b;
        if (r.empty()) { fprintf(stderr, "getFullAXTree failed at %d\n", i); break; }
    }

    // 3. dom_snapshot-equivalent JS eval
    std::vector<double> dom_ms;
    double dom_bytes = 0;
    const char *dom_expr = "{\"expression\":\"JSON.stringify([...document.querySelectorAll('a,button,input')].slice(0,120).map((e,i)=>({i,t:e.tagName,tx:(e.innerText||'').slice(0,40)})))\",\"returnByValue\":true}";
    for (int i = 0; i < std::min(iters, 20); i++) {
        double b = 0;
        double t0 = now_ms();
        std::string r = cdp_call(ws, "Runtime.evaluate", dom_expr, &b);
        dom_ms.push_back(now_ms() - t0);
        if (b > 0) dom_bytes = b;
        if (r.empty()) break;
    }

    tandem_cdp_ws_close(ws);
    printf("{\"label\":\"%s\",\"ws_open_ms\":%.3f,\"preload_ok\":%s,\"eval_n\":%zu,\"eval_p50_ms\":%.3f,\"eval_p90_ms\":%.3f,\"eval_min_ms\":%.3f,\"ax_n\":%zu,\"ax_p50_ms\":%.3f,\"ax_p90_ms\":%.3f,\"ax_bytes\":%.0f,\"dom_n\":%zu,\"dom_p50_ms\":%.3f,\"dom_p90_ms\":%.3f,\"dom_bytes\":%.0f}\n",
           label, open_ms, preload.find("identifier") != std::string::npos ? "true" : "false",
           eval_ms.size(), pct(eval_ms, 50), pct(eval_ms, 90), eval_ms.empty() ? 0 : *std::min_element(eval_ms.begin(), eval_ms.end()),
           ax_ms.size(), pct(ax_ms, 50), pct(ax_ms, 90), ax_bytes,
           dom_ms.size(), pct(dom_ms, 50), pct(dom_ms, 90), dom_bytes);
    return 0;
}
