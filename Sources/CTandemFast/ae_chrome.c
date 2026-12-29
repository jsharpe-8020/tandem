#include "CTandemFast.h"

#include <ApplicationServices/ApplicationServices.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

void tandem_fast_free(void *ptr) {
    if (ptr) free(ptr);
}

static long ms_to_ticks(int timeout_ms) {
    if (timeout_ms <= 0) timeout_ms = 5000;
    if (timeout_ms > 60000) timeout_ms = 60000;
    long ticks = (long)(((int64_t)timeout_ms * 60 + 999) / 1000);
    return ticks < 6 ? 6 : ticks;
}

static char *dup_cstr(const char *s) {
    if (!s) return NULL;
    size_t n = strlen(s);
    char *out = (char *)malloc(n + 1);
    if (!out) return NULL;
    memcpy(out, s, n + 1);
    return out;
}

static char *desc_to_utf8(const AEDesc *d) {
    if (!d || d->descriptorType == typeNull) return dup_cstr("");
    AEDesc coerced = {typeNull, NULL};
    const AEDesc *src = d;
    if (d->descriptorType != typeUTF8Text) {
        if (AECoerceDesc(d, typeUTF8Text, &coerced) != noErr) {
            if (d->descriptorType == 'msng') return dup_cstr("");
            return NULL;
        }
        src = &coerced;
    }
    Size sz = AEGetDescDataSize(src);
    if (sz < 0) sz = 0;
    char *buf = (char *)malloc((size_t)sz + 1);
    if (!buf) {
        if (coerced.dataHandle) AEDisposeDesc(&coerced);
        return NULL;
    }
    if (sz > 0) {
        AEGetDescData(src, buf, sz);
    }
    buf[sz] = '\0';
    if (coerced.dataHandle) AEDisposeDesc(&coerced);
    return buf;
}

static char *extract_reply_error(const AppleEvent *reply) {
    AEDesc errDesc = {typeNull, NULL};
    if (AEGetParamDesc(reply, keyErrorString, typeWildCard, &errDesc) == noErr) {
        char *msg = desc_to_utf8(&errDesc);
        AEDisposeDesc(&errDesc);
        if (msg && msg[0] != '\0') return msg;
        free(msg);
    }
    return NULL;
}

static OSStatus check_reply_err(const AppleEvent *reply, char **out_msg) {
    SInt32 errNum = 0;
    Size actualSize = 0;
    DescType actualType = 0;
    if (AEGetParamPtr(reply, keyErrorNumber, typeSInt32, &actualType, &errNum, sizeof(errNum), &actualSize) == noErr && errNum != 0) {
        if (out_msg) *out_msg = extract_reply_error(reply);
        return (OSStatus)errNum;
    }
    return noErr;
}

static OSStatus make_target(pid_t pid, AEAddressDesc *out_target) {
    if (pid <= 0) return procNotFound;
    return AECreateDesc(typeKernelProcessID, &pid, sizeof(pid), out_target);
}

static OSStatus make_tab_spec(int64_t win_id, int64_t tab_id, AEDesc *out_spec) {
    if (win_id <= 0 || tab_id <= 0) return paramErr;
    AEDesc nullDesc = {typeNull, NULL};
    AEDesc winKey = {typeNull, NULL};
    AEDesc winSpec = {typeNull, NULL};
    AEDesc tabKey = {typeNull, NULL};

    SInt32 w32 = (SInt32)win_id;
    OSStatus err = AECreateDesc(typeSInt32, &w32, sizeof(w32), &winKey);
    if (err != noErr) return err;
    err = CreateObjSpecifier('cwin', &nullDesc, formUniqueID, &winKey, true, &winSpec);
    if (err != noErr) return err;

    SInt32 t32 = (SInt32)tab_id;
    err = AECreateDesc(typeSInt32, &t32, sizeof(t32), &tabKey);
    if (err != noErr) {
        AEDisposeDesc(&winSpec);
        return err;
    }
    err = CreateObjSpecifier('CrTb', &winSpec, formUniqueID, &tabKey, true, out_spec);
    return err;
}

static OSStatus make_all_windows_spec(AEDesc *out_wins) {
    AEDesc nullDesc = {typeNull, NULL};
    AEDesc allOrd = {typeNull, NULL};
    DescType ord = kAEAll;
    OSStatus err = AECreateDesc(typeAbsoluteOrdinal, &ord, sizeof(ord), &allOrd);
    if (err != noErr) return err;
    return CreateObjSpecifier('cwin', &nullDesc, formAbsolutePosition, &allOrd, true, out_wins);
}

static OSStatus make_all_tabs_spec(AEDesc *out_tabs) {
    AEDesc allWins = {typeNull, NULL};
    OSStatus err = make_all_windows_spec(&allWins);
    if (err != noErr) return err;
    AEDesc allOrd = {typeNull, NULL};
    DescType ord = kAEAll;
    err = AECreateDesc(typeAbsoluteOrdinal, &ord, sizeof(ord), &allOrd);
    if (err != noErr) {
        AEDisposeDesc(&allWins);
        return err;
    }
    return CreateObjSpecifier('CrTb', &allWins, formAbsolutePosition, &allOrd, true, out_tabs);
}

static OSStatus get_prop_from_spec(
    const AEAddressDesc *target,
    const AEDesc *containerSpec,
    DescType propCode,
    long ticks,
    AEDesc *out_val
) {
    AEDesc propId = {typeNull, NULL};
    AEDesc propSpec = {typeNull, NULL};
    AEDesc containerCopy = {typeNull, NULL};
    OSStatus err = AEDuplicateDesc(containerSpec, &containerCopy);
    if (err != noErr) return err;
    err = AECreateDesc(typeType, &propCode, sizeof(propCode), &propId);
    if (err != noErr) {
        AEDisposeDesc(&containerCopy);
        return err;
    }
    err = CreateObjSpecifier('prop', &containerCopy, formPropertyID, &propId, true, &propSpec);
    if (err != noErr) return err;

    AppleEvent evt = {typeNull, NULL};
    AppleEvent reply = {typeNull, NULL};
    err = AECreateAppleEvent('core', 'getd', target, kAutoGenerateReturnID, kAnyTransactionID, &evt);
    if (err != noErr) {
        AEDisposeDesc(&propSpec);
        return err;
    }
    err = AEPutParamDesc(&evt, keyDirectObject, &propSpec);
    AEDisposeDesc(&propSpec);
    if (err != noErr) {
        AEDisposeDesc(&evt);
        return err;
    }
    err = AESendMessage(&evt, &reply, kAEWaitReply | kAENeverInteract, ticks);
    AEDisposeDesc(&evt);
    if (err != noErr) {
        AEDisposeDesc(&reply);
        return err;
    }
    OSStatus rerr = check_reply_err(&reply, NULL);
    if (rerr != noErr) {
        AEDisposeDesc(&reply);
        return rerr;
    }
    err = AEGetParamDesc(&reply, keyDirectObject, typeWildCard, out_val);
    AEDisposeDesc(&reply);
    return err;
}

int tandem_ae_chrome_exec_js(
    pid_t pid,
    int64_t win_id,
    int64_t tab_id,
    const char *js_utf8,
    int timeout_ms,
    char **out_str,
    int32_t *out_osstatus
) {
    if (out_str) *out_str = NULL;
    if (out_osstatus) *out_osstatus = 0;
    if (!js_utf8) {
        if (out_osstatus) *out_osstatus = paramErr;
        return -1;
    }

    AEAddressDesc target = {typeNull, NULL};
    OSStatus err = make_target(pid, &target);
    if (err != noErr) {
        if (out_osstatus) *out_osstatus = (int32_t)err;
        return -1;
    }

    AEDesc tabSpec = {typeNull, NULL};
    err = make_tab_spec(win_id, tab_id, &tabSpec);
    if (err != noErr) {
        AEDisposeDesc(&target);
        if (out_osstatus) *out_osstatus = (int32_t)err;
        return -1;
    }

    AppleEvent evt = {typeNull, NULL};
    AppleEvent reply = {typeNull, NULL};
    err = AECreateAppleEvent('CrSu', 'ExJa', &target, kAutoGenerateReturnID, kAnyTransactionID, &evt);
    AEDisposeDesc(&target);
    if (err != noErr) {
        AEDisposeDesc(&tabSpec);
        if (out_osstatus) *out_osstatus = (int32_t)err;
        return -1;
    }

    AEPutParamDesc(&evt, keyDirectObject, &tabSpec);
    AEDisposeDesc(&tabSpec);
    AEPutParamPtr(&evt, 'JvSc', typeUTF8Text, js_utf8, (Size)strlen(js_utf8));

    err = AESendMessage(&evt, &reply, kAEWaitReply | kAENeverInteract, ms_to_ticks(timeout_ms));
    AEDisposeDesc(&evt);
    if (err != noErr) {
        AEDisposeDesc(&reply);
        if (out_osstatus) *out_osstatus = (int32_t)err;
        return -1;
    }

    char *errMsg = NULL;
    OSStatus rerr = check_reply_err(&reply, &errMsg);
    if (rerr != noErr) {
        AEDisposeDesc(&reply);
        if (out_osstatus) *out_osstatus = (int32_t)rerr;
        if (out_str) *out_str = errMsg;
        else free(errMsg);
        return -1;
    }

    AEDesc res = {typeNull, NULL};
    err = AEGetParamDesc(&reply, keyDirectObject, typeWildCard, &res);
    AEDisposeDesc(&reply);
    if (err != noErr) {
        if (out_osstatus) *out_osstatus = 0;
        if (out_str) *out_str = dup_cstr("");
        return 0;
    }

    char *utf8 = desc_to_utf8(&res);
    AEDisposeDesc(&res);
    if (out_str) *out_str = utf8 ? utf8 : dup_cstr("");
    else free(utf8);
    return 0;
}

int tandem_ae_chrome_get_tab_info(
    pid_t pid,
    int64_t win_id,
    int64_t tab_id,
    int timeout_ms,
    char **out_url,
    char **out_title,
    int32_t *out_osstatus
) {
    if (out_url) *out_url = NULL;
    if (out_title) *out_title = NULL;
    if (out_osstatus) *out_osstatus = 0;

    long ticks = ms_to_ticks(timeout_ms);
    AEAddressDesc target = {typeNull, NULL};
    OSStatus err = make_target(pid, &target);
    if (err != noErr) {
        if (out_osstatus) *out_osstatus = (int32_t)err;
        return -1;
    }

    AEDesc tabSpec = {typeNull, NULL};
    err = make_tab_spec(win_id, tab_id, &tabSpec);
    if (err != noErr) {
        AEDisposeDesc(&target);
        if (out_osstatus) *out_osstatus = (int32_t)err;
        return -1;
    }

    AEDesc urlDesc = {typeNull, NULL};
    err = get_prop_from_spec(&target, &tabSpec, 'URL ', ticks, &urlDesc);
    if (err != noErr) {
        AEDisposeDesc(&tabSpec);
        AEDisposeDesc(&target);
        if (out_osstatus) *out_osstatus = (int32_t)err;
        return -1;
    }
    char *urlStr = desc_to_utf8(&urlDesc);
    AEDisposeDesc(&urlDesc);

    char *titleStr = NULL;
    if (out_title) {
        AEDesc titleDesc = {typeNull, NULL};
        if (get_prop_from_spec(&target, &tabSpec, 'pnam', ticks, &titleDesc) == noErr) {
            titleStr = desc_to_utf8(&titleDesc);
            AEDisposeDesc(&titleDesc);
        }
    }

    AEDisposeDesc(&tabSpec);
    AEDisposeDesc(&target);

    if (out_url) *out_url = urlStr ? urlStr : dup_cstr("");
    else free(urlStr);
    if (out_title) *out_title = titleStr ? titleStr : dup_cstr("");
    else free(titleStr);
    return 0;
}

int tandem_ae_chrome_set_url(
    pid_t pid,
    int64_t win_id,
    int64_t tab_id,
    const char *url_utf8,
    int timeout_ms,
    int32_t *out_osstatus
) {
    if (out_osstatus) *out_osstatus = 0;
    if (!url_utf8) {
        if (out_osstatus) *out_osstatus = paramErr;
        return -1;
    }

    AEAddressDesc target = {typeNull, NULL};
    OSStatus err = make_target(pid, &target);
    if (err != noErr) {
        if (out_osstatus) *out_osstatus = (int32_t)err;
        return -1;
    }

    AEDesc tabSpec = {typeNull, NULL};
    err = make_tab_spec(win_id, tab_id, &tabSpec);
    if (err != noErr) {
        AEDisposeDesc(&target);
        if (out_osstatus) *out_osstatus = (int32_t)err;
        return -1;
    }

    DescType urlCode = 'URL ';
    AEDesc propId = {typeNull, NULL};
    AEDesc propSpec = {typeNull, NULL};
    err = AECreateDesc(typeType, &urlCode, sizeof(urlCode), &propId);
    if (err != noErr) {
        AEDisposeDesc(&tabSpec);
        AEDisposeDesc(&target);
        if (out_osstatus) *out_osstatus = (int32_t)err;
        return -1;
    }
    err = CreateObjSpecifier('prop', &tabSpec, formPropertyID, &propId, true, &propSpec);
    if (err != noErr) {
        AEDisposeDesc(&target);
        if (out_osstatus) *out_osstatus = (int32_t)err;
        return -1;
    }

    AppleEvent evt = {typeNull, NULL};
    AppleEvent reply = {typeNull, NULL};
    err = AECreateAppleEvent('core', 'setd', &target, kAutoGenerateReturnID, kAnyTransactionID, &evt);
    AEDisposeDesc(&target);
    if (err != noErr) {
        AEDisposeDesc(&propSpec);
        if (out_osstatus) *out_osstatus = (int32_t)err;
        return -1;
    }
    AEPutParamDesc(&evt, keyDirectObject, &propSpec);
    AEDisposeDesc(&propSpec);
    AEPutParamPtr(&evt, keyAEData, typeUTF8Text, url_utf8, (Size)strlen(url_utf8));

    err = AESendMessage(&evt, &reply, kAEWaitReply | kAENeverInteract, ms_to_ticks(timeout_ms));
    AEDisposeDesc(&evt);
    if (err != noErr) {
        AEDisposeDesc(&reply);
        if (out_osstatus) *out_osstatus = (int32_t)err;
        return -1;
    }
    OSStatus rerr = check_reply_err(&reply, NULL);
    AEDisposeDesc(&reply);
    if (rerr != noErr) {
        if (out_osstatus) *out_osstatus = (int32_t)rerr;
        return -1;
    }
    return 0;
}

int tandem_ae_chrome_close_tab(
    pid_t pid,
    int64_t win_id,
    int64_t tab_id,
    int timeout_ms,
    int32_t *out_osstatus
) {
    if (out_osstatus) *out_osstatus = 0;
    AEAddressDesc target = {typeNull, NULL};
    OSStatus err = make_target(pid, &target);
    if (err != noErr) {
        if (out_osstatus) *out_osstatus = (int32_t)err;
        return -1;
    }

    AEDesc tabSpec = {typeNull, NULL};
    err = make_tab_spec(win_id, tab_id, &tabSpec);
    if (err != noErr) {
        AEDisposeDesc(&target);
        if (out_osstatus) *out_osstatus = (int32_t)err;
        return -1;
    }

    AppleEvent evt = {typeNull, NULL};
    AppleEvent reply = {typeNull, NULL};
    err = AECreateAppleEvent('core', 'clos', &target, kAutoGenerateReturnID, kAnyTransactionID, &evt);
    AEDisposeDesc(&target);
    if (err != noErr) {
        AEDisposeDesc(&tabSpec);
        if (out_osstatus) *out_osstatus = (int32_t)err;
        return -1;
    }
    AEPutParamDesc(&evt, keyDirectObject, &tabSpec);
    AEDisposeDesc(&tabSpec);

    err = AESendMessage(&evt, &reply, kAEWaitReply | kAENeverInteract, ms_to_ticks(timeout_ms));
    AEDisposeDesc(&evt);
    if (err != noErr) {
        AEDisposeDesc(&reply);
        if (out_osstatus) *out_osstatus = (int32_t)err;
        return -1;
    }
    OSStatus rerr = check_reply_err(&reply, NULL);
    AEDisposeDesc(&reply);
    if (rerr != noErr) {
        if (out_osstatus) *out_osstatus = (int32_t)rerr;
        return -1;
    }
    return 0;
}

// Dynamic string builder for RS/US record serialization.
typedef struct {
    char *buf;
    size_t len;
    size_t cap;
} SB;

static int sb_reserve(SB *sb, size_t extra) {
    if (sb->len + extra + 1 <= sb->cap) return 0;
    size_t newCap = sb->cap ? sb->cap * 2 : 1024;
    while (newCap < sb->len + extra + 1) newCap *= 2;
    char *p = (char *)realloc(sb->buf, newCap);
    if (!p) return -1;
    sb->buf = p;
    sb->cap = newCap;
    return 0;
}

static void sb_append(SB *sb, const char *s, size_t n) {
    if (n == 0 || sb_reserve(sb, n) != 0) return;
    memcpy(sb->buf + sb->len, s, n);
    sb->len += n;
    sb->buf[sb->len] = '\0';
}

static void sb_append_cstr(SB *sb, const char *s) {
    if (!s) return;
    sb_append(sb, s, strlen(s));
}

static void sb_append_char(SB *sb, char c) {
    sb_append(sb, &c, 1);
}

static void desc_bounds_to_csv(const AEDesc *d, char *out, size_t out_sz) {
    out[0] = '\0';
    if (!d) return;
    long n = 0;
    if (AECountItems(d, &n) == noErr && n == 4) {
        int vals[4] = {0, 0, 0, 0};
        for (long i = 1; i <= 4; i++) {
            AEDesc item = {typeNull, NULL};
            AEKeyword kw = 0;
            if (AEGetNthDesc(d, i, typeWildCard, &kw, &item) == noErr) {
                char *s = desc_to_utf8(&item);
                if (s) { vals[i - 1] = atoi(s); free(s); }
                AEDisposeDesc(&item);
            }
        }
        snprintf(out, out_sz, "%d,%d,%d,%d", vals[0], vals[1], vals[2], vals[3]);
    }
}

int tandem_ae_chrome_list_tabs(
    pid_t pid,
    int timeout_ms,
    char **out_records,
    int32_t *out_osstatus
) {
    if (out_records) *out_records = NULL;
    if (out_osstatus) *out_osstatus = 0;

    long ticks = ms_to_ticks(timeout_ms);
    AEAddressDesc target = {typeNull, NULL};
    OSStatus err = make_target(pid, &target);
    if (err != noErr) {
        if (out_osstatus) *out_osstatus = (int32_t)err;
        return -1;
    }

    AEDesc allWins = {typeNull, NULL};
    AEDesc allTabs = {typeNull, NULL};
    if (make_all_windows_spec(&allWins) != noErr || make_all_tabs_spec(&allTabs) != noErr) {
        AEDisposeDesc(&allWins);
        AEDisposeDesc(&allTabs);
        AEDisposeDesc(&target);
        if (out_osstatus) *out_osstatus = memFullErr;
        return -1;
    }

    AEDesc winIds = {typeNull, NULL}, winActive = {typeNull, NULL}, winBounds = {typeNull, NULL};
    AEDesc tabIds = {typeNull, NULL}, tabUrls = {typeNull, NULL}, tabTitles = {typeNull, NULL};

    err = get_prop_from_spec(&target, &allWins, 'ID  ', ticks, &winIds);
    if (err == noErr) err = get_prop_from_spec(&target, &allWins, 'acTI', ticks, &winActive);
    if (err == noErr) get_prop_from_spec(&target, &allWins, 'pbnd', ticks, &winBounds);
    if (err == noErr) err = get_prop_from_spec(&target, &allTabs, 'ID  ', ticks, &tabIds);
    if (err == noErr) err = get_prop_from_spec(&target, &allTabs, 'URL ', ticks, &tabUrls);
    if (err == noErr) err = get_prop_from_spec(&target, &allTabs, 'pnam', ticks, &tabTitles);

    AEDisposeDesc(&allWins);
    AEDisposeDesc(&allTabs);
    AEDisposeDesc(&target);

    if (err != noErr) {
        AEDisposeDesc(&winIds); AEDisposeDesc(&winActive); AEDisposeDesc(&winBounds);
        AEDisposeDesc(&tabIds); AEDisposeDesc(&tabUrls); AEDisposeDesc(&tabTitles);
        if (err == -1719 || err == errAENoSuchObject) {
            if (out_records) *out_records = dup_cstr("");
            return 0;
        }
        if (out_osstatus) *out_osstatus = (int32_t)err;
        return -1;
    }

    long wCount = 0;
    AECountItems(&winIds, &wCount);
    if (wCount <= 0) {
        AEDisposeDesc(&winIds); AEDisposeDesc(&winActive); AEDisposeDesc(&winBounds);
        AEDisposeDesc(&tabIds); AEDisposeDesc(&tabUrls); AEDisposeDesc(&tabTitles);
        if (out_records) *out_records = dup_cstr("");
        return 0;
    }

    SB sb = {NULL, 0, 0};
    sb_reserve(&sb, 1024);

    for (long w = 1; w <= wCount; w++) {
        AEKeyword kw = 0;
        AEDesc wIdDesc = {typeNull, NULL}, wActDesc = {typeNull, NULL}, wBndDesc = {typeNull, NULL};
        AEDesc tIdList = {typeNull, NULL}, tUrlList = {typeNull, NULL}, tTitleList = {typeNull, NULL};

        if (AEGetNthDesc(&winIds, w, typeWildCard, &kw, &wIdDesc) != noErr) continue;
        char *wIdStr = desc_to_utf8(&wIdDesc);
        AEDisposeDesc(&wIdDesc);

        int activeIdx = 0;
        if (AEGetNthDesc(&winActive, w, typeWildCard, &kw, &wActDesc) == noErr) {
            char *s = desc_to_utf8(&wActDesc);
            if (s) { activeIdx = atoi(s); free(s); }
            AEDisposeDesc(&wActDesc);
        }

        char bStr[64] = "";
        if (winBounds.descriptorType != typeNull && AEGetNthDesc(&winBounds, w, typeWildCard, &kw, &wBndDesc) == noErr) {
            desc_bounds_to_csv(&wBndDesc, bStr, sizeof(bStr));
            AEDisposeDesc(&wBndDesc);
        }

        if (AEGetNthDesc(&tabIds, w, typeAEList, &kw, &tIdList) == noErr &&
            AEGetNthDesc(&tabUrls, w, typeAEList, &kw, &tUrlList) == noErr &&
            AEGetNthDesc(&tabTitles, w, typeAEList, &kw, &tTitleList) == noErr) {
            long tCount = 0;
            AECountItems(&tIdList, &tCount);
            for (long t = 1; t <= tCount; t++) {
                AEDesc idD = {typeNull, NULL}, urlD = {typeNull, NULL}, ttlD = {typeNull, NULL};
                if (AEGetNthDesc(&tIdList, t, typeWildCard, &kw, &idD) != noErr) continue;
                AEGetNthDesc(&tUrlList, t, typeWildCard, &kw, &urlD);
                AEGetNthDesc(&tTitleList, t, typeWildCard, &kw, &ttlD);

                char *tIdStr = desc_to_utf8(&idD);
                char *urlStr = desc_to_utf8(&urlD);
                char *ttlStr = desc_to_utf8(&ttlD);
                AEDisposeDesc(&idD); AEDisposeDesc(&urlD); AEDisposeDesc(&ttlD);

                if (sb.len > 0) sb_append_char(&sb, 0x1E); // RS
                char numBuf[32];
                snprintf(numBuf, sizeof(numBuf), "%ld", w);
                sb_append_cstr(&sb, numBuf); sb_append_char(&sb, 0x1F);
                snprintf(numBuf, sizeof(numBuf), "%ld", t);
                sb_append_cstr(&sb, numBuf); sb_append_char(&sb, 0x1F);
                sb_append_cstr(&sb, (t == activeIdx) ? "true" : "false"); sb_append_char(&sb, 0x1F);
                sb_append_cstr(&sb, wIdStr ? wIdStr : ""); sb_append_char(&sb, 0x1F);
                sb_append_cstr(&sb, tIdStr ? tIdStr : ""); sb_append_char(&sb, 0x1F);
                sb_append_cstr(&sb, bStr); sb_append_char(&sb, 0x1F);
                sb_append_cstr(&sb, urlStr ? urlStr : ""); sb_append_char(&sb, 0x1F);
                sb_append_cstr(&sb, ttlStr ? ttlStr : "");

                free(tIdStr); free(urlStr); free(ttlStr);
            }
        }
        AEDisposeDesc(&tIdList); AEDisposeDesc(&tUrlList); AEDisposeDesc(&tTitleList);
        free(wIdStr);
    }

    AEDisposeDesc(&winIds); AEDisposeDesc(&winActive); AEDisposeDesc(&winBounds);
    AEDisposeDesc(&tabIds); AEDisposeDesc(&tabUrls); AEDisposeDesc(&tabTitles);

    if (out_records) *out_records = sb.buf ? sb.buf : dup_cstr("");
    else free(sb.buf);
    return 0;
}
