#pragma once
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef void (*mc_event_callback)(void *context, const char *page, const char *event, const char *json);
typedef void *(*mc_popup_callback)(void *context, const char *opener, const char *url, char *identifier, size_t capacity);
void *mc_application(void);
int mc_compiled(void);
const char *mc_start(const char *framework, const char *helper, const char *profile,
                     mc_event_callback callback, mc_popup_callback popup, void *context);
int mc_create(const char *identifier, void *parent_view, const char *url);
void mc_resize(const char *identifier, int width, int height);
void mc_focus(const char *identifier);
void mc_restrict_origin(const char *identifier, const char *origin);
void mc_navigate(const char *identifier, const char *url);
void mc_back(const char *identifier);
void mc_forward(const char *identifier);
void mc_reload(const char *identifier);
void mc_stop(const char *identifier);
void mc_close(const char *identifier);
int mc_devtools(const char *identifier, const char *json);
void mc_dialog(const char *identifier, int accept, const char *text);
void mc_shutdown(void);
int mc_helper_main(int argc, char **argv);
#ifdef __cplusplus
}
#endif
