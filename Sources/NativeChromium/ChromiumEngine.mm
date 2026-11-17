#import <AppKit/AppKit.h>
#include "NativeChromium.h"

#if MIMPLI_CHROMIUM
#include "include/cef_app.h"
#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "include/cef_cookie.h"
#include "include/cef_request_context.h"
#include "include/cef_request_handler.h"
#include <atomic>
#include <memory>
#include "include/cef_parser.h"
#include "include/cef_sandbox_mac.h"
#include "include/wrapper/cef_library_loader.h"
#include <map>
#include <set>
#include <crt_externs.h>
#include <string>

namespace {
mc_event_callback event_callback = nullptr;
mc_popup_callback popup_callback = nullptr;
void *event_context = nullptr;
bool initialized = false;
bool stopping = false;
NSTimer *pump_timer = nil;
double pump_deadline = 0;
struct Page {
    CefRefPtr<CefBrowser> browser;
    CefRefPtr<CefRegistration> observation;
    CefRefPtr<CefJSDialogCallback> dialog;
};
std::map<std::string, Page> pages;
std::set<std::string> pending_pages;
std::map<std::string, std::string> restricted_origins;
std::string origin_of(const std::string& value) {
    CefURLParts parts;
    if (!CefParseURL(value, parts)) return "";
    std::string scheme = CefString(&parts.scheme), host = CefString(&parts.host), port = CefString(&parts.port);
    if ((scheme != "https" && scheme != "http") || host.empty()) return "";
    if ((scheme == "https" && port == "443") || (scheme == "http" && port == "80")) port.clear();
    return scheme + "://" + host + (port.empty() ? "" : ":" + port);
}
bool permitted_navigation(const std::string& id, const std::string& url) {
    auto restriction = restricted_origins.find(id);
    return restriction == restricted_origins.end() || url == "about:blank" || origin_of(url) == restriction->second;
}
std::map<std::pair<std::string, int>, std::string> pending_popups;

void emit(const std::string& id, const char *type, NSDictionary *value = @{}) {
    if (!event_callback) return;
    NSData *data = [NSJSONSerialization dataWithJSONObject:value options:0 error:nil];
    NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    event_callback(event_context, id.c_str(), type, json.UTF8String ?: "{}");
}

void schedule_pump(int64_t delay) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!initialized || stopping) return;
        double deadline = NSProcessInfo.processInfo.systemUptime + MAX(0, delay) / 1000.0;
        if (pump_timer && pump_deadline <= deadline) return;
        [pump_timer invalidate];
        pump_deadline = deadline;
        pump_timer = [NSTimer timerWithTimeInterval:MAX(0.001, deadline - NSProcessInfo.processInfo.systemUptime)
                                           repeats:NO block:^(NSTimer *) {
            pump_timer = nil;
            if (initialized && !stopping) {
                CefDoMessageLoopWork();
                // CEF's official external-pump implementation requires a 30fps
                // watchdog: some IPC wakeups do not schedule work themselves.
                if (!pages.empty() || !pending_pages.empty()) schedule_pump(33);
            }
        }];
        [NSRunLoop.mainRunLoop addTimer:pump_timer forMode:NSRunLoopCommonModes];
    });
}

class EngineApp final : public CefApp, public CefBrowserProcessHandler {
public:
    CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override { return this; }
    void OnContextInitialized() override { emit("", "ready"); }
    void OnScheduleMessagePumpWork(int64_t delay) override { schedule_pump(delay); }
    void OnBeforeCommandLineProcessing(const CefString&, CefRefPtr<CefCommandLine> command) override {
        command->AppendSwitch("no-first-run");
        command->AppendSwitch("no-default-browser-check");
        command->AppendSwitch("disable-session-crashed-bubble");
    }
private:
    IMPLEMENT_REFCOUNTING(EngineApp);
};

class StoreFlushed final : public CefCompletionCallback {
    std::shared_ptr<std::atomic_bool> done;
public:
    explicit StoreFlushed(std::shared_ptr<std::atomic_bool> value) : done(std::move(value)) {}
    void OnComplete() override { done->store(true); }
private:
    IMPLEMENT_REFCOUNTING(StoreFlushed);
};

class DevToolsObserver final : public CefDevToolsMessageObserver {
    std::string identifier;
public:
    explicit DevToolsObserver(std::string id) : identifier(std::move(id)) {}
    bool OnDevToolsMessage(CefRefPtr<CefBrowser>, const void *message, size_t size) override {
        if (event_callback && !stopping) {
            std::string json(static_cast<const char *>(message), size);
            event_callback(event_context, identifier.c_str(), "devtools", json.c_str());
        }
        return true;
    }
private:
    IMPLEMENT_REFCOUNTING(DevToolsObserver);
};

class PageClient final : public CefClient, public CefLifeSpanHandler,
                         public CefDisplayHandler, public CefLoadHandler,
                         public CefDownloadHandler, public CefJSDialogHandler, public CefRequestHandler {
    std::string identifier;
public:
    explicit PageClient(std::string id) : identifier(std::move(id)) {}
    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
    CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
    CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
    CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return this; }
    CefRefPtr<CefJSDialogHandler> GetJSDialogHandler() override { return this; }
    CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
    bool OnBeforeBrowse(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, CefRefPtr<CefRequest> request, bool, bool) override {
        if (permitted_navigation(identifier, request->GetURL())) return false;
        if (frame->IsMain()) emit(identifier, "navigation_blocked", @{ @"url": @(request->GetURL().ToString().c_str()) });
        return true;
    }
    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
        pending_pages.erase(identifier);
        for (auto entry = pending_popups.begin(); entry != pending_popups.end();) {
            if (entry->second == identifier) entry = pending_popups.erase(entry);
            else ++entry;
        }
        auto host = browser->GetHost();
        pages[identifier] = {browser, host->AddDevToolsMessageObserver(new DevToolsObserver(identifier)), nullptr};
        NSView *view = (__bridge NSView *)host->GetWindowHandle();
        view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        view.frame = view.superview.bounds;
        host->SetFocus(false);
        host->SetAccessibilityState(STATE_ENABLED);
        emit(identifier, "created");
        if (stopping) host->CloseBrowser(true);
    }
    bool DoClose(CefRefPtr<CefBrowser> browser) override {
        // Destroy only CEF's child view. Returning false would close the entire workspace window.
        NSView *view = (__bridge NSView *)browser->GetHost()->GetWindowHandle();
        // App termination can run inside a main-queue callback. A run-loop
        // selector remains serviceable there; dispatch_async(main) would stall
        // teardown and prevent Chromium from flushing its profile.
        [view performSelector:@selector(removeFromSuperview) onThread:NSThread.mainThread
                   withObject:nil waitUntilDone:NO];
        return true;
    }
    void OnBeforeClose(CefRefPtr<CefBrowser>) override {
        pages.erase(identifier); restricted_origins.erase(identifier);
        emit(identifier, "closed");
    }
    bool OnBeforePopup(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, int popup_id,
                       const CefString& url, const CefString&, WindowOpenDisposition, bool,
                       const CefPopupFeatures&, CefWindowInfo& info, CefRefPtr<CefClient>& client,
                       CefBrowserSettings&, CefRefPtr<CefDictionaryValue>&, bool*) override {
        if (!popup_callback || stopping || !permitted_navigation(identifier, url)) return true;
        char id[128] = {};
        void *parent = popup_callback(event_context, identifier.c_str(), url.ToString().c_str(), id, sizeof(id));
        if (!parent || !id[0]) return true;
        // Install policy before CEF creates/navigates the child. Checking only
        // the initial URL would let an allowed popup redirect to another origin.
        auto restriction = restricted_origins.find(identifier);
        if (restriction != restricted_origins.end()) restricted_origins[id] = restriction->second;
        NSView *view = (__bridge NSView *)parent;
        info.SetAsChild(parent, CefRect(0, 0, MAX(1, view.bounds.size.width), MAX(1, view.bounds.size.height)));
        info.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
        client = new PageClient(id);
        pending_pages.insert(id);
        pending_popups[{identifier, popup_id}] = id;
        return false;
    }
    void OnBeforePopupAborted(CefRefPtr<CefBrowser>, int popup_id) override {
        auto found = pending_popups.find({identifier, popup_id});
        if (found == pending_popups.end()) return;
        auto id = found->second;
        pending_popups.erase(found); pending_pages.erase(id); restricted_origins.erase(id);
        emit(id, "closed");
    }
    void OnAddressChange(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, const CefString& url) override {
        if (frame->IsMain()) emit(identifier, "address", @{ @"url": @(url.ToString().c_str()) });
    }
    void OnTitleChange(CefRefPtr<CefBrowser>, const CefString& title) override {
        emit(identifier, "title", @{ @"title": @(title.ToString().c_str()) });
    }
    void OnLoadingStateChange(CefRefPtr<CefBrowser>, bool loading, bool back, bool forward) override {
        emit(identifier, "loading", @{ @"loading": @(loading), @"back": @(back), @"forward": @(forward) });
    }
    void OnLoadError(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, ErrorCode code,
                     const CefString& text, const CefString&) override {
        if (frame->IsMain() && code != ERR_ABORTED) emit(identifier, "error", @{ @"message": @(text.ToString().c_str()) });
    }
    bool OnBeforeDownload(CefRefPtr<CefBrowser>, CefRefPtr<CefDownloadItem>, const CefString& suggested,
                          CefRefPtr<CefBeforeDownloadCallback> callback) override {
        NSString *name = [@(suggested.ToString().c_str()) lastPathComponent];
        if (!name.length || [name isEqual:@"."] || [name isEqual:@".."]) name = @"Download";
        NSURL *folder = [NSFileManager.defaultManager URLsForDirectory:NSDownloadsDirectory inDomains:NSUserDomainMask].firstObject;
        NSURL *file = [folder URLByAppendingPathComponent:name];
        for (int suffix = 1; [NSFileManager.defaultManager fileExistsAtPath:file.path]; ++suffix) {
            NSString *candidate = [NSString stringWithFormat:@"%@ (%d)%@%@", name.stringByDeletingPathExtension, suffix,
                                   name.pathExtension.length ? @"." : @"", name.pathExtension];
            file = [folder URLByAppendingPathComponent:candidate];
        }
        callback->Continue(file.path.UTF8String, false);
        return true;
    }
    void OnDownloadUpdated(CefRefPtr<CefBrowser>, CefRefPtr<CefDownloadItem> item,
                           CefRefPtr<CefDownloadItemCallback>) override {
        if (item->IsComplete()) emit(identifier, "download", @{ @"path": @(item->GetFullPath().ToString().c_str()) });
    }
    bool OnJSDialog(CefRefPtr<CefBrowser>, const CefString& origin, JSDialogType type,
                    const CefString& text, const CefString& initial, CefRefPtr<CefJSDialogCallback> callback,
                    bool&) override {
        pages[identifier].dialog = callback;
        emit(identifier, "dialog", @{ @"origin": @(origin.ToString().c_str()), @"type": @(type),
             @"message": @(text.ToString().c_str()), @"initial": @(initial.ToString().c_str()) });
        return true;
    }
    void OnResetDialogState(CefRefPtr<CefBrowser>) override {
        auto found = pages.find(identifier);
        if (found != pages.end()) found->second.dialog = nullptr;
        emit(identifier, "dialog_closed");
    }

private:
    IMPLEMENT_REFCOUNTING(PageClient);
};

CefRefPtr<CefBrowser> browser_for(const char *identifier) {
    auto found = pages.find(identifier);
    return found == pages.end() ? nullptr : found->second.browser;
}
}

int mc_compiled(void) { return 1; }
const char *mc_start(const char *framework, const char *helper, const char *profile,
                     mc_event_callback callback, mc_popup_callback popup, void *context) {
    if (initialized) return nullptr;
    if (!NSThread.isMainThread) return "Chromium must start on the main thread.";
    if (![NSApp respondsToSelector:@selector(isHandlingSendEvent)]) return "Chromium requires the Mimpli application event loop.";
    std::string library = std::string(framework) + "/Chromium Embedded Framework";
    if (!cef_load_library(library.c_str())) return "Could not load the verified Chromium framework.";
    event_callback = callback; popup_callback = popup; event_context = context;
    CefSettings settings;
    CefString(&settings.framework_dir_path) = framework;
    CefString(&settings.main_bundle_path) = NSBundle.mainBundle.bundlePath.UTF8String;
    CefString(&settings.browser_subprocess_path) = helper;
    CefString(&settings.root_cache_path) = profile;
    CefString(&settings.cache_path) = std::string(profile) + "/Default";
    CefString(&settings.log_file) = std::string(profile) + "/chromium.log";
    settings.log_severity = LOGSEVERITY_ERROR;
    settings.external_message_pump = true;
    settings.persist_session_cookies = true;
    // Never request the generic Chromium Safe Storage item used by other apps.
    // The key protects only this Mimpli channel's dedicated browser profile.
    std::string channel = NSBundle.mainBundle.bundleIdentifier.UTF8String ?: "com.agentdouble.mimpli";
    CefString(&settings.keychain_service_name) = channel + ".chromium.safe-storage";
    CefString(&settings.keychain_account_name) = channel;
    CefMainArgs args(*_NSGetArgc(), *_NSGetArgv());
    initialized = true;
    if (!CefInitialize(args, settings, new EngineApp(), nullptr)) {
        initialized = false; return "Chromium initialization failed. See the Chromium log in Mimpli’s data folder.";
    }
    schedule_pump(0);
    return nullptr;
}
int mc_create(const char *identifier, void *parent, const char *url) {
    if (!initialized || stopping || pages.contains(identifier) || pending_pages.contains(identifier)) return 0;
    NSView *view = (__bridge NSView *)parent;
    CefWindowInfo info;
    info.SetAsChild(parent, CefRect(0, 0, MAX(1, view.bounds.size.width), MAX(1, view.bounds.size.height)));
    info.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
    pending_pages.insert(identifier);
    bool created = CefBrowserHost::CreateBrowser(info, new PageClient(identifier), url, CefBrowserSettings(), nullptr, CefRequestContext::GetGlobalContext());
    if (!created) pending_pages.erase(identifier);
    else schedule_pump(0);
    return created;
}
void mc_resize(const char *id, int width, int height) {
    if (auto browser = browser_for(id)) {
        NSView *view = (__bridge NSView *)browser->GetHost()->GetWindowHandle();
        view.frame = NSMakeRect(0, 0, MAX(1, width), MAX(1, height));
        browser->GetHost()->NotifyMoveOrResizeStarted();
    }
}
void mc_focus(const char *id) { if (auto b = browser_for(id)) b->GetHost()->SetFocus(true); }
void mc_restrict_origin(const char *id, const char *origin) {
    if (!id) return;
    const auto value = origin_of(origin ?: "");
    if (value.empty()) restricted_origins.erase(id);
    else restricted_origins[id] = value;
}
void mc_navigate(const char *id, const char *url) { if (auto b = browser_for(id)) b->GetMainFrame()->LoadURL(url); }
void mc_back(const char *id) { if (auto b = browser_for(id)) b->GoBack(); }
void mc_forward(const char *id) { if (auto b = browser_for(id)) b->GoForward(); }
void mc_reload(const char *id) { if (auto b = browser_for(id)) b->Reload(); }
void mc_stop(const char *id) { if (auto b = browser_for(id)) b->StopLoad(); }
void mc_close(const char *id) { if (auto b = browser_for(id)) b->GetHost()->CloseBrowser(true); }
int mc_devtools(const char *id, const char *json) {
    if (auto b = browser_for(id)) return b->GetHost()->SendDevToolsMessage(json, strlen(json));
    return 0;
}
void mc_dialog(const char *id, int accept, const char *text) {
    auto found = pages.find(id);
    if (found != pages.end() && found->second.dialog) {
        auto callback = found->second.dialog; found->second.dialog = nullptr;
        callback->Continue(accept, text);
    }
}
void mc_shutdown(void) {
    if (!initialized) return;
    stopping = true;
    [pump_timer invalidate]; pump_timer = nil;
    // Chromium batches cookie writes. Explicitly await the store before
    // process teardown so a quick quit/reopen keeps fresh sign-in cookies.
    auto done = std::make_shared<std::atomic_bool>(false);
    auto cookies = CefCookieManager::GetGlobalManager(nullptr);
    if (cookies && cookies->FlushStore(new StoreFlushed(done))) {
        NSDate *flush_deadline = [NSDate dateWithTimeIntervalSinceNow:3];
        while (!done->load() && flush_deadline.timeIntervalSinceNow > 0) {
            CefDoMessageLoopWork();
            [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.005]];
        }
        if (!done->load()) NSLog(@"Mimpli Chromium cookie store flush timed out.");
    }
    cookies = nullptr;
    auto snapshot = pages;
    for (auto& [id, page] : snapshot) page.browser->GetHost()->CloseBrowser(true);
    snapshot.clear();
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
    while ((!pages.empty() || !pending_pages.empty()) && deadline.timeIntervalSinceNow > 0) {
        @autoreleasepool {
            CefDoMessageLoopWork();
            [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.005]];
        }
    }
    if (!pages.empty() || !pending_pages.empty()) NSLog(@"Mimpli Chromium page teardown timed out.");
    event_callback = nullptr; popup_callback = nullptr;
    if (pages.empty() && pending_pages.empty()) {
        CefShutdown(); initialized = false;
    }
}
int mc_helper_main(int argc, char **argv) {
    CefScopedSandboxContext sandbox;
    if (!sandbox.Initialize(argc, argv)) return 1;
    CefScopedLibraryLoader loader;
    if (!loader.LoadInHelper()) return 1;
    return CefExecuteProcess(CefMainArgs(argc, argv), nullptr, nullptr);
}

#else
int mc_compiled(void) { return 0; }
const char *mc_start(const char*, const char*, const char*, mc_event_callback, mc_popup_callback, void*) { return "Build the Chromium SDK with scripts/prepare-chromium.py first."; }
int mc_create(const char*, void*, const char*) { return 0; }
void mc_resize(const char*, int, int) {}
void mc_focus(const char*) {}
void mc_restrict_origin(const char*, const char*) {}
void mc_navigate(const char*, const char*) {}
void mc_back(const char*) {}
void mc_forward(const char*) {}
void mc_reload(const char*) {}
void mc_stop(const char*) {}
void mc_close(const char*) {}
int mc_devtools(const char*, const char*) { return 0; }
void mc_dialog(const char*, int, const char*) {}
void mc_shutdown(void) {}
int mc_helper_main(int, char**) { return 1; }
#endif
