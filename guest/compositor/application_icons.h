#ifndef NP_APPLICATION_ICONS_H
#define NP_APPLICATION_ICONS_H
#include <gio/gio.h>
/* Wire values shared with ApplicationIconFormat on the Mac. */
enum np_application_icon_format { NP_APPLICATION_ICON_PNG = 1, NP_APPLICATION_ICON_SVG = 2 };
#define NP_APPLICATION_ICON_MAX_BYTES (1024u * 1024u)
/* SVG is sent verbatim for AppKit to render; raster icons remain PNG thumbnails. */
GBytes *np_application_icon(GIcon *icon, enum np_application_icon_format *format);
char *np_application_icon_path(GIcon *icon);
void np_application_icons_init(void);
#endif
