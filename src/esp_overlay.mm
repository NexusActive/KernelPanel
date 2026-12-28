// src/esp_overlay.mm — System-wide CAContext global overlay + UIWindow fallback (ARM64 iOS)
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include <objc/message.h>
#include <math.h>
#include "types.h"

static void draw_esp_contents(
    CGContextRef cg,
    CGFloat w,
    CGFloat h,
    const EntitySnapshot *entities,
    uint32_t entityCount,
    AppConfig config
) {
    if (!cg || !config.esp_enabled) return;

    // Enemy counter pill at top-center
    uint32_t visibleCount = 0;
    if (entities) {
        for (uint32_t i = 0; i < entityCount; i++) {
            if (!entities[i].is_dead) visibleCount++;
        }
    }
    NSString *cntText = [NSString stringWithFormat:@"%u", visibleCount];
    NSDictionary *cntAttrs = @{
        NSFontAttributeName: [UIFont monospacedSystemFontOfSize:13.0 weight:UIFontWeightBold],
        NSForegroundColorAttributeName: (visibleCount > 0) ? [UIColor systemRedColor] : [UIColor whiteColor]
    };
    CGSize cntSize = [cntText sizeWithAttributes:cntAttrs];
    CGRect pillRect = CGRectMake((w - cntSize.width - 16.0) * 0.5, 28.0, cntSize.width + 16.0, cntSize.height + 6.0);
    CGContextSetFillColorWithColor(cg, [UIColor colorWithWhite:0.0 alpha:0.55].CGColor);
    CGContextFillRect(cg, pillRect);
    [cntText drawAtPoint:CGPointMake(pillRect.origin.x + 8.0, pillRect.origin.y + 3.0) withAttributes:cntAttrs];

    // Draw FOV circle when aimbot is enabled
    if (config.aim_enabled) {
        CGFloat fovRadius = (config.aim_fov_deg / 60.0f) * (h * 0.5f);
        CGContextSetStrokeColorWithColor(cg, [UIColor colorWithWhite:1.0 alpha:0.45].CGColor);
        CGContextSetLineWidth(cg, 1.2);
        CGContextAddEllipseInRect(cg, CGRectMake(w * 0.5 - fovRadius, h * 0.5 - fovRadius, fovRadius * 2.0, fovRadius * 2.0));
        CGContextStrokePath(cg);
    }

    if (!entities || entityCount == 0) return;

    NSDictionary *labelAttrs = @{
        NSFontAttributeName: [UIFont monospacedSystemFontOfSize:10.0 weight:UIFontWeightSemibold],
        NSForegroundColorAttributeName: [UIColor whiteColor]
    };

    for (uint32_t i = 0; i < entityCount; i++) {
        const EntitySnapshot &e = entities[i];
        if (!e.on_screen || e.is_dead) continue;

        CGFloat boxH = fabs(e.screen_root.y - e.screen_head.y) * 1.15;
        if (boxH < 8.0) boxH = 8.0;
        CGFloat boxW = boxH * 0.52;
        CGFloat boxX = e.screen_head.x - boxW * 0.5;
        CGFloat boxY = e.screen_head.y - boxH * 0.10;

        UIColor *color = e.is_knocked ? [UIColor orangeColor]
                        : (e.is_bot ? [UIColor cyanColor] : [UIColor redColor]);

        if (config.esp_boxes) {
            CGContextSetStrokeColorWithColor(cg, color.CGColor);
            CGContextSetLineWidth(cg, 1.5);
            CGContextStrokeRect(cg, CGRectMake(boxX, boxY, boxW, boxH));
        }

        if (config.esp_lines) {
            CGContextSetStrokeColorWithColor(cg, [color colorWithAlphaComponent:0.55].CGColor);
            CGContextSetLineWidth(cg, 1.0);
            CGContextMoveToPoint(cg, w * 0.5, 0.0);
            CGContextAddLineToPoint(cg, e.screen_head.x, boxY);
            CGContextStrokePath(cg);
        }

        if (config.esp_health && e.max_hp > 0) {
            float hpFrac = fmaxf(0.0f, fminf(1.0f, (float)e.hp / (float)e.max_hp));
            CGFloat barX = boxX - 5.0;
            CGContextSetFillColorWithColor(cg, [UIColor colorWithWhite:0.0 alpha:0.6].CGColor);
            CGContextFillRect(cg, CGRectMake(barX, boxY, 3.0, boxH));
            CGContextSetFillColorWithColor(cg, [UIColor greenColor].CGColor);
            CGContextFillRect(cg, CGRectMake(barX, boxY + boxH * (1.0 - hpFrac), 3.0, boxH * hpFrac));
        }

        if (config.esp_names || config.esp_distance) {
            NSString *tag = [NSString stringWithFormat:@"%s [%.0fm]",
                             config.esp_names ? e.nickname : "",
                             config.esp_distance ? e.distance : 0.0f];
            [tag drawAtPoint:CGPointMake(boxX, boxY - 13.0) withAttributes:labelAttrs];
        }
    }
}

@interface FFVNOverlayLayer : CALayer
@property (nonatomic, assign) const EntitySnapshot *entities;
@property (nonatomic, assign) uint32_t entityCount;
@property (nonatomic, assign) AppConfig config;
@end

@implementation FFVNOverlayLayer

- (void)drawInContext:(CGContextRef)ctx {
    if (!ctx) return;
    UIGraphicsPushContext(ctx);
    draw_esp_contents(ctx, self.bounds.size.width, self.bounds.size.height,
                      self.entities, self.entityCount, self.config);
    UIGraphicsPopContext();
}

@end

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
    draw_esp_contents(UIGraphicsGetCurrentContext(), rect.size.width, rect.size.height,
                      self.entities, self.entityCount, self.config);
}

@end

static id g_global_context = nil;
static FFVNOverlayLayer *g_global_layer = nil;
static UIWindow *g_overlay_window = nil;
static FFVNOverlayView *g_overlay_view = nil;

static void update_global_layer_geometry(void) {
    if (!g_global_layer) return;
    UIScreen *scr = [UIScreen mainScreen];
    CGFloat scale = scr.scale > 0.0 ? scr.scale : 2.0;
    CGSize nativePx = scr.nativeBounds.size;
    CGFloat portW = nativePx.width / scale;
    CGFloat portH = nativePx.height / scale;
    if (portW > portH) {
        CGFloat tmp = portW; portW = portH; portH = tmp;
    }
    CGFloat landW = portH;
    CGFloat landH = portW;

    UIDeviceOrientation orient = [UIDevice currentDevice].orientation;
    CGFloat angle = (orient == UIDeviceOrientationLandscapeRight) ? -M_PI_2 : M_PI_2;

    g_global_layer.bounds = CGRectMake(0.0, 0.0, landW, landH);
    g_global_layer.position = CGPointMake(portW * 0.5, portH * 0.5);
    g_global_layer.affineTransform = CGAffineTransformMakeRotation(angle);
    g_global_layer.contentsScale = scale;
}

static bool init_global_cacontext(void) {
    Class caCtxCls = NSClassFromString(@"CAContext");
    if (!caCtxCls) return false;

    SEL remoteSel = NSSelectorFromString(@"remoteContextWithOptions:");
    if (![caCtxCls respondsToSelector:remoteSel]) return false;

    NSDictionary *opts = @{ @"displayName": @"LCD", @"displayId": @1 };
    id ctx = ((id (*)(id, SEL, id))objc_msgSend)(caCtxCls, remoteSel, opts);
    if (!ctx) {
        ctx = ((id (*)(id, SEL, id))objc_msgSend)(caCtxCls, remoteSel, @{});
    }
    if (!ctx) return false;

    SEL setLevelSel = NSSelectorFromString(@"setLevel:");
    if ([ctx respondsToSelector:setLevelSel]) {
        ((void (*)(id, SEL, float))objc_msgSend)(ctx, setLevelSel, 100000.0f);
    }

    FFVNOverlayLayer *layer = [FFVNOverlayLayer layer];
    layer.backgroundColor = [UIColor clearColor].CGColor;
    layer.opaque = NO;

    g_global_context = ctx;
    g_global_layer = layer;
    update_global_layer_geometry();

    SEL setLayerSel = NSSelectorFromString(@"setLayer:");
    if ([ctx respondsToSelector:setLayerSel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(ctx, setLayerSel, layer);
    }
    [CATransaction flush];
    return true;
}

extern "C" void esp_overlay_init(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_global_context && init_global_cacontext()) {
            [[UIDevice currentDevice] beginGeneratingDeviceOrientationNotifications];
            return;
        }

        if (g_overlay_window) return;
        CGRect bounds = [UIScreen mainScreen].bounds;
        if (@available(iOS 13.0, *)) {
            UIWindowScene *activeScene = nil;
            for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                if ([scene isKindOfClass:[UIWindowScene class]] &&
                    scene.activationState == UISceneActivationStateForegroundActive) {
                    activeScene = (UIWindowScene *)scene;
                    break;
                }
            }
            if (activeScene) {
                g_overlay_window = [[UIWindow alloc] initWithWindowScene:activeScene];
                g_overlay_window.frame = bounds;
            } else {
                g_overlay_window = [[UIWindow alloc] initWithFrame:bounds];
            }
        } else {
            g_overlay_window = [[UIWindow alloc] initWithFrame:bounds];
        }
        g_overlay_window.windowLevel = UIWindowLevelAlert + 100.0;
        g_overlay_window.backgroundColor = [UIColor clearColor];
        g_overlay_window.userInteractionEnabled = NO;

        g_overlay_view = [[FFVNOverlayView alloc] initWithFrame:bounds];
        UIViewController *vc = [[UIViewController alloc] init];
        vc.view = g_overlay_view;
        g_overlay_window.rootViewController = vc;
        g_overlay_window.hidden = NO;
    });
}

extern "C" void esp_overlay_submit(const EntitySnapshot *entities, uint32_t count, AppConfig cfg) {
    static EntitySnapshot s_frame_buf[MAX_ENTITIES];
    uint32_t copy_cnt = (count > MAX_ENTITIES) ? MAX_ENTITIES : count;
    if (copy_cnt > 0 && entities) {
        memcpy(s_frame_buf, entities, copy_cnt * sizeof(EntitySnapshot));
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_global_layer) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            update_global_layer_geometry();
            g_global_layer.entities = s_frame_buf;
            g_global_layer.entityCount = copy_cnt;
            g_global_layer.config = cfg;
            [g_global_layer setNeedsDisplay];
            [CATransaction commit];
            [CATransaction flush];
        } else if (g_overlay_view) {
            g_overlay_view.entities = s_frame_buf;
            g_overlay_view.entityCount = copy_cnt;
            g_overlay_view.config = cfg;
            [g_overlay_view setNeedsDisplay];
        }
    });
}
