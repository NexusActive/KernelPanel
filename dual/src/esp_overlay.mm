// src/esp_overlay.mm — System-wide SBSAccessibilityWindowHostingController ESP overlay (ARM64 iOS)
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>
#include <objc/message.h>
#include <math.h>
#include "types.h"

static id g_window_hosting_ctrl = nil;
static id g_fbs_orientation_observer = nil;
static UIInterfaceOrientation g_active_interface_orient = UIInterfaceOrientationLandscapeRight;

extern "C" void ffvn_start_orientation_observer(void (^on_change)(void)) {
    static dispatch_once_t onceToken;
    static NSMutableArray *s_callbacks = nil;
    if (on_change) {
        if (!s_callbacks) s_callbacks = [NSMutableArray array];
        [s_callbacks addObject:[on_change copy]];
    }
    dispatch_once(&onceToken, ^{
        dlopen("/System/Library/PrivateFrameworks/FrontBoardServices.framework/FrontBoardServices", RTLD_NOW);
        Class cls = NSClassFromString(@"FBSOrientationObserver");
        if (cls) {
            g_fbs_orientation_observer = [[cls alloc] init];
            SEL activeSel = sel_registerName("activeInterfaceOrientation");
            if ([g_fbs_orientation_observer respondsToSelector:activeSel]) {
                long long initOrient = ((long long (*)(id, SEL))objc_msgSend)(g_fbs_orientation_observer, activeSel);
                if (initOrient >= 1 && initOrient <= 4) {
                    g_active_interface_orient = (UIInterfaceOrientation)initOrient;
                }
            }
            SEL setHandlerSel = sel_registerName("setHandler:");
            if ([g_fbs_orientation_observer respondsToSelector:setHandlerSel]) {
                void (^handler)(id) = ^(id update) {
                    SEL orientSel = sel_registerName("orientation");
                    if (update && [update respondsToSelector:orientSel]) {
                        long long newOrient = ((long long (*)(id, SEL))objc_msgSend)(update, orientSel);
                        if (newOrient >= 1 && newOrient <= 4) {
                            dispatch_async(dispatch_get_main_queue(), ^{
                                g_active_interface_orient = (UIInterfaceOrientation)newOrient;
                                for (void (^cb)(void) in s_callbacks) {
                                    cb();
                                }
                            });
                        }
                    }
                };
                ((void (*)(id, SEL, id))objc_msgSend)(g_fbs_orientation_observer, setHandlerSel, handler);
            }
        }
    });
}

extern "C" void ffvn_apply_device_orientation(UIWindow *window, UIView *contentView) {
    if (!window || !contentView) return;
    UIScreen *scr = [UIScreen mainScreen];
    CGFloat scale = scr.scale > 0.0 ? scr.scale : 2.0;
    CGSize nativePx = scr.nativeBounds.size;
    CGFloat portW = nativePx.width / scale;
    CGFloat portH = nativePx.height / scale;
    if (portW > portH) {
        CGFloat tmp = portW; portW = portH; portH = tmp;
    }

    CGRect portFrame = CGRectMake(0.0, 0.0, portW, portH);
    if (!CGRectEqualToRect(window.frame, portFrame)) {
        window.frame = portFrame;
    }
    if (window.rootViewController && window.rootViewController.view != contentView) {
        if (!CGRectEqualToRect(window.rootViewController.view.frame, portFrame)) {
            window.rootViewController.view.frame = portFrame;
        }
    }

    UIInterfaceOrientation orient = g_active_interface_orient;
    if (!g_fbs_orientation_observer) {
        UIDeviceOrientation raw = [UIDevice currentDevice].orientation;
        if (raw == UIDeviceOrientationPortrait) orient = UIInterfaceOrientationPortrait;
        else if (raw == UIDeviceOrientationLandscapeLeft) orient = UIInterfaceOrientationLandscapeRight;
        else if (raw == UIDeviceOrientationLandscapeRight) orient = UIInterfaceOrientationLandscapeLeft;
    }

    CGAffineTransform xf = CGAffineTransformIdentity;
    CGRect viewBounds = portFrame;
    if (orient == UIInterfaceOrientationLandscapeRight) {
        viewBounds = CGRectMake(0.0, 0.0, portH, portW);
        xf = CGAffineTransformMakeRotation(M_PI_2);
    } else if (orient == UIInterfaceOrientationLandscapeLeft) {
        viewBounds = CGRectMake(0.0, 0.0, portH, portW);
        xf = CGAffineTransformMakeRotation(-M_PI_2);
    } else if (orient == UIInterfaceOrientationPortraitUpsideDown) {
        xf = CGAffineTransformMakeRotation(M_PI);
    }

    if (!CGAffineTransformEqualToTransform(contentView.transform, xf)) {
        contentView.transform = xf;
    }
    if (!CGRectEqualToRect(contentView.bounds, viewBounds)) {
        contentView.bounds = viewBounds;
    }
    contentView.center = CGPointMake(portW * 0.5, portH * 0.5);
}

extern "C" void ffvn_host_window_systemwide(UIWindow *window, double level) {
    if (!window) return;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_NOW);
        Class cls = NSClassFromString(@"SBSAccessibilityWindowHostingController");
        if (cls) {
            g_window_hosting_ctrl = [[cls alloc] init];
        }
    });
    if (!g_window_hosting_ctrl) return;

    SEL ctxSel = sel_registerName("_contextId");
    SEL regSel = sel_registerName("registerWindowWithContextID:atLevel:");
    if ([window respondsToSelector:ctxSel] && [g_window_hosting_ctrl respondsToSelector:regSel]) {
        uint32_t ctxId = ((uint32_t (*)(id, SEL))objc_msgSend)(window, ctxSel);
        if (ctxId != 0) {
            ((void (*)(id, SEL, uint32_t, double))objc_msgSend)(g_window_hosting_ctrl, regSel, ctxId, level);
        }
    }
}

@interface FFVNOverlayView : UIView
@property (nonatomic, assign) const EntitySnapshot *entities;
@property (nonatomic, assign) uint32_t entityCount;
@property (nonatomic, assign) AppConfig config;
@end

@implementation FFVNOverlayView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        self.userInteractionEnabled = NO;
    }
    return self;
}

- (void)drawRect:(CGRect)rect {
    if (!self.config.esp_enabled) return;

    CGContextRef cg = UIGraphicsGetCurrentContext();
    if (!cg) return;

    CGFloat w = rect.size.width;
    CGFloat h = rect.size.height;

    // Bold enemy counter at top-center (no box background, matching reference UI)
    uint32_t visibleCount = 0;
    if (self.entities) {
        for (uint32_t i = 0; i < self.entityCount; i++) {
            if (!self.entities[i].is_dead &&
                (self.config.esp_max_dist <= 1.0f || self.entities[i].distance <= self.config.esp_max_dist)) {
                visibleCount++;
            }
        }
    }
    NSString *cntText = [NSString stringWithFormat:@"%u", visibleCount];
    NSShadow *cntShadow = [[NSShadow alloc] init];
    cntShadow.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.85];
    cntShadow.shadowOffset = CGSizeMake(0.0, 1.0);
    cntShadow.shadowBlurRadius = 2.0;
    NSDictionary *cntAttrs = @{
        NSFontAttributeName: [UIFont systemFontOfSize:20.0 weight:UIFontWeightHeavy],
        NSForegroundColorAttributeName: (visibleCount > 0) ? [UIColor colorWithRed:1.0 green:0.15 blue:0.15 alpha:1.0] : [UIColor whiteColor],
        NSShadowAttributeName: cntShadow
    };
    CGSize cntSize = [cntText sizeWithAttributes:cntAttrs];
    if (self.config.esp_count) {
        [cntText drawAtPoint:CGPointMake((w - cntSize.width) * 0.5, 24.0) withAttributes:cntAttrs];
    }

    // Draw FOV circle when aimbot & FOV Circle are enabled
    if (self.config.aim_enabled && self.config.esp_fov_circle) {
        CGFloat fovRadius = (self.config.aim_fov_deg / 60.0f) * (h * 0.5f);
        CGContextSetStrokeColorWithColor(cg, [UIColor colorWithWhite:1.0 alpha:0.55].CGColor);
        CGContextSetLineWidth(cg, 1.1);
        CGContextAddEllipseInRect(cg, CGRectMake(w * 0.5 - fovRadius, h * 0.5 - fovRadius, fovRadius * 2.0, fovRadius * 2.0));
        CGContextStrokePath(cg);
    }

    // Center Crosshair (MINDO-style)
    if (self.config.esp_crosshair) {
        CGFloat cx = w * 0.5, cy = h * 0.5;
        CGContextSetStrokeColorWithColor(cg, [UIColor colorWithRed:0.20 green:0.95 blue:0.95 alpha:0.90].CGColor);
        CGContextSetLineWidth(cg, 1.3);
        CGContextMoveToPoint(cg, cx - 7.0, cy); CGContextAddLineToPoint(cg, cx - 2.5, cy);
        CGContextMoveToPoint(cg, cx + 2.5, cy); CGContextAddLineToPoint(cg, cx + 7.0, cy);
        CGContextMoveToPoint(cg, cx, cy - 7.0); CGContextAddLineToPoint(cg, cx, cy - 2.5);
        CGContextMoveToPoint(cg, cx, cy + 2.5); CGContextAddLineToPoint(cg, cx, cy + 7.0);
        CGContextStrokePath(cg);
    }

    if (!self.entities || self.entityCount == 0) return;

    NSDictionary *nameAttrs = @{
        NSFontAttributeName: [UIFont systemFontOfSize:8.0 weight:UIFontWeightBold],
        NSForegroundColorAttributeName: [UIColor whiteColor]
    };
    NSDictionary *distAttrs = @{
        NSFontAttributeName: [UIFont monospacedDigitSystemFontOfSize:8.0 weight:UIFontWeightBold],
        NSForegroundColorAttributeName: [UIColor whiteColor],
        NSShadowAttributeName: cntShadow
    };

    for (uint32_t i = 0; i < self.entityCount; i++) {
        const EntitySnapshot &e = self.entities[i];
        if (e.is_dead) continue;
        if (self.config.esp_max_dist > 1.0f && e.distance > self.config.esp_max_dist) continue;
        if (!e.on_screen) {
            if (self.config.esp_alert360) {
                CGFloat r = fmin(w, h) * 0.40;
                CGFloat ang = e.offscreen_angle;
                CGFloat ax = w * 0.5 + cosf(ang) * r;
                CGFloat ay = h * 0.5 + sinf(ang) * r;
                CGFloat sz = 7.0;
                UIColor *aCol = e.is_bot ? [UIColor colorWithRed:1.0 green:0.25 blue:0.25 alpha:0.85]
                                         : [UIColor colorWithRed:1.0 green:0.85 blue:0.15 alpha:0.90];
                CGContextSetFillColorWithColor(cg, aCol.CGColor);
                CGContextMoveToPoint(cg, ax + cosf(ang) * sz, ay + sinf(ang) * sz);
                CGContextAddLineToPoint(cg, ax + cosf(ang + 2.4f) * sz * 0.75, ay + sinf(ang + 2.4f) * sz * 0.75);
                CGContextAddLineToPoint(cg, ax + cosf(ang - 2.4f) * sz * 0.75, ay + sinf(ang - 2.4f) * sz * 0.75);
                CGContextClosePath(cg);
                CGContextFillPath(cg);
            }
            continue;
        }

        CGFloat boxH = fabs(e.screen_root.y - e.screen_head.y) * 1.15;
        if (boxH < 8.0) boxH = 8.0;
        CGFloat boxW = boxH * 0.52;
        CGFloat boxX = e.screen_head.x - boxW * 0.5;
        CGFloat boxY = e.screen_head.y - boxH * 0.10;
        CGFloat centerX = boxX + boxW * 0.5;

        // White for real players, Red for bots (Orange if knocked)
        UIColor *lineColor = e.is_bot ? [UIColor redColor] : [UIColor whiteColor];
        UIColor *boxColor  = e.is_knocked ? [UIColor orangeColor] : lineColor;

        if (self.config.esp_boxes) {
            CGContextSetStrokeColorWithColor(cg, boxColor.CGColor);
            CGContextSetLineWidth(cg, 1.1);
            if (self.config.esp_corner_box) {
                CGFloat cl = fmin(boxW, boxH) * 0.25;
                // Top-left
                CGContextMoveToPoint(cg, boxX, boxY + cl); CGContextAddLineToPoint(cg, boxX, boxY); CGContextAddLineToPoint(cg, boxX + cl, boxY);
                // Top-right
                CGContextMoveToPoint(cg, boxX + boxW - cl, boxY); CGContextAddLineToPoint(cg, boxX + boxW, boxY); CGContextAddLineToPoint(cg, boxX + boxW, boxY + cl);
                // Bottom-left
                CGContextMoveToPoint(cg, boxX, boxY + boxH - cl); CGContextAddLineToPoint(cg, boxX, boxY + boxH); CGContextAddLineToPoint(cg, boxX + cl, boxY + boxH);
                // Bottom-right
                CGContextMoveToPoint(cg, boxX + boxW - cl, boxY + boxH); CGContextAddLineToPoint(cg, boxX + boxW, boxY + boxH); CGContextAddLineToPoint(cg, boxX + boxW, boxY + boxH - cl);
                CGContextStrokePath(cg);
            } else {
                CGContextStrokeRect(cg, CGRectMake(boxX, boxY, boxW, boxH));
            }
        }

        // AimTargetLine from screen center to locked target bone
        if (self.config.esp_target_line && self.config.aim_enabled && self.config.locked_target_ptr == e.player_ptr) {
            CGPoint aimPt = CGPointMake(e.screen_head.x, e.screen_head.y);
            if (self.config.aim_bone == BONE_NECK && e.has_skeleton)       aimPt = CGPointMake(e.screen_neck.x, e.screen_neck.y);
            else if (self.config.aim_bone == BONE_TORSO && e.has_skeleton) aimPt = CGPointMake(e.screen_torso.x, e.screen_torso.y);
            CGContextSetStrokeColorWithColor(cg, [UIColor systemYellowColor].CGColor);
            CGContextSetLineWidth(cg, 1.4);
            CGContextMoveToPoint(cg, w * 0.5, h * 0.5);
            CGContextAddLineToPoint(cg, aimPt.x, aimPt.y);
            CGContextStrokePath(cg);
        }

        if (self.config.esp_skeleton && e.has_skeleton) {
            CGContextSetStrokeColorWithColor(cg, [UIColor colorWithRed:0.20 green:0.95 blue:0.95 alpha:0.90].CGColor);
            CGContextSetLineWidth(cg, 1.15);

            CGFloat hr = fmax(2.0, boxH * 0.075);
            CGContextAddEllipseInRect(cg, CGRectMake(e.screen_head.x - hr, e.screen_head.y - hr, hr * 2.0, hr * 2.0));

            // Spine: Head -> Neck -> Chest -> Hips
            CGContextMoveToPoint(cg, e.screen_head.x, e.screen_head.y);
            CGContextAddLineToPoint(cg, e.screen_neck.x, e.screen_neck.y);
            CGContextAddLineToPoint(cg, e.screen_torso.x, e.screen_torso.y);
            CGContextAddLineToPoint(cg, e.screen_hips.x, e.screen_hips.y);

            // Left arm: Chest -> L_Shoulder -> L_Elbow -> L_Hand
            CGContextMoveToPoint(cg, e.screen_torso.x, e.screen_torso.y);
            CGContextAddLineToPoint(cg, e.screen_l_shoulder.x, e.screen_l_shoulder.y);
            CGContextAddLineToPoint(cg, e.screen_l_elbow.x, e.screen_l_elbow.y);
            CGContextAddLineToPoint(cg, e.screen_l_hand.x, e.screen_l_hand.y);

            // Right arm: Chest -> R_Shoulder -> R_Elbow -> R_Hand
            CGContextMoveToPoint(cg, e.screen_torso.x, e.screen_torso.y);
            CGContextAddLineToPoint(cg, e.screen_r_shoulder.x, e.screen_r_shoulder.y);
            CGContextAddLineToPoint(cg, e.screen_r_elbow.x, e.screen_r_elbow.y);
            CGContextAddLineToPoint(cg, e.screen_r_hand.x, e.screen_r_hand.y);

            // Left leg: Hips -> L_Knee -> L_Foot
            CGContextMoveToPoint(cg, e.screen_hips.x, e.screen_hips.y);
            CGContextAddLineToPoint(cg, e.screen_l_knee.x, e.screen_l_knee.y);
            CGContextAddLineToPoint(cg, e.screen_l_foot.x, e.screen_l_foot.y);

            // Right leg: Hips -> R_Knee -> R_Foot
            CGContextMoveToPoint(cg, e.screen_hips.x, e.screen_hips.y);
            CGContextAddLineToPoint(cg, e.screen_r_knee.x, e.screen_r_knee.y);
            CGContextAddLineToPoint(cg, e.screen_r_foot.x, e.screen_r_foot.y);
            CGContextStrokePath(cg);

            CGPoint aimPt = CGPointMake(e.screen_head.x, e.screen_head.y);
            if (self.config.aim_bone == BONE_NECK)       aimPt = CGPointMake(e.screen_neck.x, e.screen_neck.y);
            else if (self.config.aim_bone == BONE_TORSO) aimPt = CGPointMake(e.screen_torso.x, e.screen_torso.y);
            CGContextSetFillColorWithColor(cg, [UIColor systemYellowColor].CGColor);
            CGContextFillEllipseInRect(cg, CGRectMake(aimPt.x - 2.2, aimPt.y - 2.2, 4.4, 4.4));
        }

        if (self.config.esp_lines) {
            CGContextSetStrokeColorWithColor(cg, [lineColor colorWithAlphaComponent:0.75].CGColor);
            CGContextSetLineWidth(cg, 0.9);
            CGContextMoveToPoint(cg, w * 0.5, 24.0 + cntSize.height + 2.0);
            CGContextAddLineToPoint(cg, centerX, boxY);
            CGContextStrokePath(cg);
        }

        if (self.config.esp_health && e.max_hp > 0) {
            float hpFrac = fmaxf(0.0f, fminf(1.0f, (float)e.hp / (float)e.max_hp));
            CGFloat barX = boxX - 4.5;
            CGContextSetFillColorWithColor(cg, [UIColor colorWithWhite:0.0 alpha:0.65].CGColor);
            CGContextFillRect(cg, CGRectMake(barX, boxY, 2.5, boxH));
            CGContextSetFillColorWithColor(cg, [UIColor colorWithRed:0.15 green:0.95 blue:0.25 alpha:1.0].CGColor);
            CGContextFillRect(cg, CGRectMake(barX, boxY + boxH * (1.0 - hpFrac), 2.5, boxH * hpFrac));
        }

        if (self.config.esp_names && e.nickname[0] != '\0') {
            NSString *rawName = [NSString stringWithUTF8String:e.nickname];
            if (rawName.length > 10) {
                rawName = [[rawName substringToIndex:10] stringByAppendingString:@".."];
            }
            CGSize nSz = [rawName sizeWithAttributes:nameAttrs];
            CGFloat pillW = nSz.width + 8.0;
            CGFloat pillH = nSz.height + 3.0;
            CGRect namePill = CGRectMake(centerX - pillW * 0.5, boxY - pillH - 2.0, pillW, pillH);
            CGContextSetFillColorWithColor(cg, [UIColor colorWithWhite:0.0 alpha:0.75].CGColor);
            CGContextFillRect(cg, namePill);
            [rawName drawAtPoint:CGPointMake(namePill.origin.x + 4.0, namePill.origin.y + 1.5) withAttributes:nameAttrs];
        }

        if (self.config.esp_distance) {
            NSString *distStr = [NSString stringWithFormat:@"[%.0fM]", e.distance];
            CGSize dSz = [distStr sizeWithAttributes:distAttrs];
            [distStr drawAtPoint:CGPointMake(centerX - dSz.width * 0.5, boxY + boxH + 2.0) withAttributes:distAttrs];
        }
    }
}

@end

@interface FFVNOverlayWindow : UIWindow
@end

@implementation FFVNOverlayWindow
- (BOOL)_isWindowServerHostingManaged { return NO; }
- (BOOL)_ignoresHitTest { return YES; }
- (BOOL)_usesWindowServerHitTesting { return NO; }
- (BOOL)_wantsSceneAssociation { return YES; }
@end

static FFVNOverlayWindow *g_overlay_window = nil;
static FFVNOverlayView *g_overlay_view = nil;
static UITextField *g_secure_field = nil;
static bool g_secure_active = false;

static void apply_hide_screenshot(bool hide) {
    if (!g_overlay_window || !g_overlay_view || hide == g_secure_active) return;
    g_secure_active = hide;
    if (!g_secure_field) {
        g_secure_field = [[UITextField alloc] initWithFrame:g_overlay_window.bounds];
        g_secure_field.secureTextEntry = YES;
        g_secure_field.userInteractionEnabled = NO;
        g_secure_field.backgroundColor = [UIColor clearColor];
    }
    UIView *rootView = g_overlay_window.rootViewController.view;
    if (hide) {
        g_secure_field.secureTextEntry = YES;
        UIView *secCanvas = g_secure_field.subviews.firstObject ?: g_secure_field;
        secCanvas.userInteractionEnabled = NO;
        if (g_secure_field.superview != rootView) {
            [rootView addSubview:g_secure_field];
        }
        [secCanvas addSubview:g_overlay_view];
    } else {
        [rootView addSubview:g_overlay_view];
        [g_secure_field removeFromSuperview];
    }
}

extern "C" void esp_overlay_init(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_overlay_window) {
            g_overlay_window.hidden = NO;
            ffvn_start_orientation_observer(^{
            if (g_overlay_window && g_overlay_view) {
                ffvn_apply_device_orientation(g_overlay_window, g_overlay_view);
            }
        });
        ffvn_apply_device_orientation(g_overlay_window, g_overlay_view);
        ffvn_host_window_systemwide(g_overlay_window, 100000.0);
            return;
        }
        CGRect bounds = [UIScreen mainScreen].bounds;
        g_overlay_window = [[FFVNOverlayWindow alloc] initWithFrame:bounds];
        g_overlay_window.windowLevel = UIWindowLevelAlert + 100.0;
        g_overlay_window.backgroundColor = [UIColor clearColor];
        g_overlay_window.userInteractionEnabled = NO;

        g_overlay_view = [[FFVNOverlayView alloc] initWithFrame:bounds];
        UIViewController *vc = [[UIViewController alloc] init];
        vc.view = [[UIView alloc] initWithFrame:bounds];
        vc.view.backgroundColor = [UIColor clearColor];
        vc.view.userInteractionEnabled = NO;
        [vc.view addSubview:g_overlay_view];
        g_overlay_window.rootViewController = vc;
        g_overlay_window.hidden = NO;

        ffvn_start_orientation_observer(^{
            if (g_overlay_window && g_overlay_view) {
                ffvn_apply_device_orientation(g_overlay_window, g_overlay_view);
            }
        });
        ffvn_apply_device_orientation(g_overlay_window, g_overlay_view);
        ffvn_host_window_systemwide(g_overlay_window, 100000.0);

        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            (void)note;
            if (g_overlay_window) {
                g_overlay_window.hidden = NO;
                ffvn_start_orientation_observer(^{
            if (g_overlay_window && g_overlay_view) {
                ffvn_apply_device_orientation(g_overlay_window, g_overlay_view);
            }
        });
        ffvn_apply_device_orientation(g_overlay_window, g_overlay_view);
        ffvn_host_window_systemwide(g_overlay_window, 100000.0);
            }
        }];
    });
}

extern "C" void esp_overlay_submit(const EntitySnapshot *entities, uint32_t count, AppConfig cfg) {
    if (!g_overlay_view) return;
    static EntitySnapshot s_frame_buf[MAX_ENTITIES];
    uint32_t copy_cnt = (count > MAX_ENTITIES) ? MAX_ENTITIES : count;
    if (copy_cnt > 0 && entities) {
        memcpy(s_frame_buf, entities, copy_cnt * sizeof(EntitySnapshot));
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        apply_hide_screenshot(cfg.hide_screenshot);
        ffvn_apply_device_orientation(g_overlay_window, g_overlay_view);
        g_overlay_view.entities = s_frame_buf;
        g_overlay_view.entityCount = copy_cnt;
        g_overlay_view.config = cfg;
        [g_overlay_view setNeedsDisplay];
    });
}
