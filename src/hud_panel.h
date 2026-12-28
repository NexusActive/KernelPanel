// src/hud_panel.h — Shared draggable floating icon & toggleable HUD panel interface
#ifndef FFVN_HUD_PANEL_H
#define FFVN_HUD_PANEL_H

#include "types.h"

#ifdef __cplusplus
extern "C" {
#endif

void      hud_panel_init(AppConfig initial_cfg, void (*on_attach_tap)(void));
AppConfig hud_panel_get_config(void);
void      hud_panel_set_status(const char *text, bool is_attached);

#ifdef __cplusplus
}
#endif

#endif // FFVN_HUD_PANEL_H
