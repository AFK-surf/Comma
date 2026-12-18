// QuickCuaPointer (QuickCuaViews.swift). One panel, owned by the main thread.
// The system pointer belongs to the person throughout.
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#include <errno.h>
#include <signal.h>

#if __has_feature(objc_arc)
#define Drop(x) ((void)0)
#else
#define Drop(x) [(x) release]
#endif

static NSString *const active = @"com.comma.cua.daemonCursorActive";
static NSString *const idle = @"com.comma.cua.daemonCursorIdle";
static NSString *const query = @"com.comma.cua.daemonCursorQuery";
static const CGFloat size = 30.8;
static NSPanel *panel;
static CALayer *tip;
static CAShapeLayer *ring;
static BOOL opened, leaving;
static NSUInteger generation;

static void makePanel(void) {
    panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0,0,1,1)
        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
        backing:NSBackingStoreBuffered defer:NO];
    panel.opaque = NO;
    panel.backgroundColor = NSColor.clearColor;
    panel.hasShadow = NO;
    panel.ignoresMouseEvents = YES;
    panel.level = NSPopUpMenuWindowLevel + 1;
    panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
        NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorStationary |
        NSWindowCollectionBehaviorIgnoresCycle;
    panel.animationBehavior = NSWindowAnimationBehaviorNone;
    panel.hidesOnDeactivate = NO;
    [panel setReleasedWhenClosed:NO];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    panel.sharingType = NSWindowSharingNone;
#pragma clang diagnostic pop
    panel.contentView.wantsLayer = YES;

    tip = [CALayer layer];
    tip.opacity = 0;
    [panel.contentView.layer addSublayer:tip];
    NSColor *blue = [NSColor colorWithSRGBRed:16./255 green:64./255 blue:242./255 alpha:1];
    CGFloat r = size * .45;
    ring = [CAShapeLayer layer];
    CGPathRef circle = CGPathCreateWithEllipseInRect(CGRectMake(-r,-r,2*r,2*r), NULL);
    ring.path = circle;
    CGPathRelease(circle);
    ring.fillColor = [blue colorWithAlphaComponent:.08].CGColor;
    ring.strokeColor = [blue colorWithAlphaComponent:.45].CGColor;
    ring.lineWidth = 1.2;
    ring.opacity = 0;
    [tip addSublayer:ring];

    CGFloat u = size / 101;
    CGPoint points[] = {{0,0},{58*u,-23*u},{30*u,-33*u},{21*u,-62*u}};
    CGMutablePathRef path = CGPathCreateMutable();
    CGPathAddLines(path,NULL,points,4);
    CGPathCloseSubpath(path);
    CAShapeLayer *arrow = [CAShapeLayer layer], *fill = [CAShapeLayer layer];
    arrow.path = fill.path = path;
    CGPathRelease(path);
    arrow.fillColor = fill.fillColor = fill.strokeColor = blue.CGColor;
    arrow.strokeColor = NSColor.whiteColor.CGColor;
    arrow.lineWidth = 4.8 * size / 28;
    fill.lineWidth = 1.6;
    arrow.lineJoin = fill.lineJoin = kCALineJoinRound;
    arrow.shadowOpacity = .32;
    arrow.shadowRadius = 1.6;
    arrow.shadowOffset = CGSizeMake(0,-1.5);
    [arrow addSublayer:fill];
    [tip addSublayer:arrow];
}

static CGPoint edge(CGPoint p, CGSize s) {
    CGFloat out = size * 1.5;
    CGFloat gaps[] = {p.x,s.width-p.x,p.y,s.height-p.y};
    CGPoint ends[] = {{-out,p.y},{s.width+out,p.y},{p.x,-out},{p.x,s.height+out}};
    int best = 0;
    for (int i=1; i<4; ++i) if (gaps[i]<gaps[best]) best=i;
    return ends[best];
}

static CAKeyframeAnimation *frames(NSString *key, NSArray *values, NSArray *times) {
    CAKeyframeAnimation *a = [CAKeyframeAnimation animationWithKeyPath:key];
    a.values = values;
    a.keyTimes = times;
    a.fillMode = kCAFillModeBackwards;
    return a;
}

static void animate(BOOL arriving, BOOL reduced, CGPoint point, CGSize screen) {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [tip removeAllAnimations];
    [ring removeAllAnimations];
    tip.position = point;
    tip.opacity = arriving ? 1 : 0;
    [CATransaction commit];
    CAKeyframeAnimation *fade = arriving ? frames(@"opacity",@[@0,@1],@[@0,@1]) :
        reduced ? frames(@"opacity",@[@1,@0],@[@0,@1]) : frames(@"opacity",@[@1,@1,@0],@[@0,@0.35,@1]);
    fade.duration = reduced ? .16 : arriving ? .14 : .32;
    [tip addAnimation:fade forKey:@"fade"];
    if (reduced) return;

    CGPoint outside = edge(point,screen);
    CGPoint a = arriving ? outside : point, b = arriving ? point : outside;
    CGFloat dx = b.x-a.x, dy = b.y-a.y, angle = dx >= 0 ? -.32 : .32;
    CGMutablePathRef arc = CGPathCreateMutable();
    CGPathMoveToPoint(arc,NULL,a.x,a.y);
    CGPathAddQuadCurveToPoint(arc,NULL,(a.x+b.x)/2-dy*.22,(a.y+b.y)/2+dx*.22,b.x,b.y);
    CAKeyframeAnimation *fly = [CAKeyframeAnimation animationWithKeyPath:@"position"];
    fly.path = arc;
    CGPathRelease(arc);
    fly.duration = arriving ? .56 : .32;
    fly.fillMode = arriving ? kCAFillModeBackwards : kCAFillModeForwards;
    fly.removedOnCompletion = arriving;
    fly.timingFunction = arriving ? [CAMediaTimingFunction functionWithControlPoints:.2 :.9 :.25 :1] :
        [CAMediaTimingFunction functionWithControlPoints:.55 :0 :.8 :.3];
    [tip addAnimation:fly forKey:@"fly"];
    CAKeyframeAnimation *lean = arriving ?
        frames(@"transform.rotation.z",@[@(angle),@(angle*.5),@(-angle*.12),@0],@[@0,@0.55,@0.85,@1]) :
        frames(@"transform.rotation.z",@[@0,@(-angle)],@[@0,@1]);
    if (arriving) {
        CAMediaTimingFunction *ease = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        lean.timingFunctions = @[ease,ease,ease];
    }
    lean.duration = fly.duration;
    [tip addAnimation:lean forKey:@"lean"];
    if (!arriving) return;
    // Delay the ripple relative to the first committed frame.
    CAKeyframeAnimation *scale = frames(@"transform.scale",@[@0.3,@1.7],@[@0,@1]);
    CAKeyframeAnimation *opacity = frames(@"opacity",@[@0,@1,@0],@[@0,@0.15,@1]);
    scale.duration = .5;
    opacity.duration = .5;
    CAAnimationGroup *burst = [CAAnimationGroup animation];
    burst.animations = @[scale, opacity];
    burst.beginTime = fly.duration * .82;
    burst.duration = .5;
    burst.fillMode = kCAFillModeBackwards;
    burst.timingFunction = [CAMediaTimingFunction functionWithControlPoints:.2 :.7 :.3 :1];
    CAAnimationGroup *land = [CAAnimationGroup animation];
    land.animations = @[burst];
    land.duration = burst.beginTime + burst.duration;
    [ring addAnimation:land forKey:@"ripple"];
}

static void hide(void) {
    ++generation;
    leaving = NO;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [tip removeAllAnimations];
    [ring removeAllAnimations];
    tip.opacity = 0;
    [CATransaction commit];
    [panel orderOut:nil];
}

static void show(BOOL reduced) {
    ++generation;
    leaving = NO;
    NSScreen *screen = NSScreen.mainScreen;
    NSPoint mouse = NSEvent.mouseLocation;
    for (NSScreen *s in NSScreen.screens) {
        if (NSPointInRect(mouse,s.frame)) { screen = s; break; }
    }
    if (!screen) return;
    if (!panel) makePanel();
    [panel setFrame:screen.frame display:NO];
    CGSize s = screen.frame.size;
    [panel orderFrontRegardless];
    animate(YES,reduced,CGPointMake(round(s.width/2),round(s.height/2)),s);
}

static BOOL alive(pid_t pid) {
    return pid > 0 && (kill(pid,0) == 0 || errno == EPERM);
}

// One exit source per live daemon showing a cursor. A late exit callback
// cannot retire a newer watch for the same PID.
@interface CommaCursorWatch : NSObject {
@public
    dispatch_source_t source;
    NSUInteger serial;
}
@end
@implementation CommaCursorWatch
- (void)dealloc {
    if (source) {
        dispatch_source_cancel(source);
#if !__has_feature(objc_arc)
        dispatch_release(source);
#endif
    }
#if !__has_feature(objc_arc)
    [super dealloc];
#endif
}
@end

static NSMutableDictionary<NSNumber *,CommaCursorWatch *> *watches;
static NSUInteger sequence;
static void follow(void) {
    if (watches.count) {
        if (leaving || panel.visible) hide();
    } else if (opened && !panel.visible) {
        show(YES);
    }
}

@interface CommaCursorObserver : NSObject
@end
@implementation CommaCursorObserver
- (void)changed:(NSNotification *)note {
    NSNumber *key = note.userInfo[@"pid"];
    if (![key isKindOfClass:NSNumber.class] || key.intValue <= 0 || ![key isEqualToNumber:@(key.intValue)]) return;
    if ([note.name isEqual:idle]) {
        [watches removeObjectForKey:key];
    } else if (!watches[key] && alive(key.intValue)) {
        CommaCursorWatch *watch = [CommaCursorWatch new];
        watch->source = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC,(uintptr_t)key.intValue,
                                               DISPATCH_PROC_EXIT,dispatch_get_main_queue());
        if (watch->source) {
            NSUInteger token = ++sequence;
            watch->serial = token;
            dispatch_source_set_event_handler(watch->source, ^{
                CommaCursorWatch *current = watches[key];
                if (current && current->serial == token) {
                    [watches removeObjectForKey:key];
                    follow();
                }
            });
            dispatch_resume(watch->source);
            if (alive(key.intValue)) watches[key] = watch;
        }
        Drop(watch);
    }
    follow();
}
- (void)motion:(NSNotification *)note {
    (void)note;
    if (leaving) hide();
    else if (opened && !watches.count) show(YES);
}
@end

static CommaCursorObserver *observer;
void comma_cua_cursor_start(void) {
    if (observer) return;
    observer = [CommaCursorObserver new];
    watches = [NSMutableDictionary new];
    NSDistributedNotificationCenter *center = NSDistributedNotificationCenter.defaultCenter;
    for (NSString *name in @[active,idle]) {
        [center addObserver:observer selector:@selector(changed:) name:name object:nil
            suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    }
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:observer selector:@selector(motion:)
        name:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification object:nil];
    [center postNotificationName:query object:nil userInfo:nil deliverImmediately:YES];
}

void comma_cua_cursor_show(void) {
    if (!observer) return;
    opened = YES;
    for (NSNumber *key in watches.allKeys) if (!alive(key.intValue)) [watches removeObjectForKey:key];
    if (watches.count) hide();
    else show(NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion);
}

void comma_cua_cursor_close(int32_t fly) {
    if (fly) {
        [NSDistributedNotificationCenter.defaultCenter postNotificationName:@"com.comma.cua.daemonStopRequested"
            object:nil userInfo:nil deliverImmediately:YES];
    }
    opened = NO;
    if (!fly || !panel.visible) { hide(); return; }
    if (leaving) return;
    leaving = YES;
    NSUInteger token = ++generation;
    BOOL reduced = NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;
    animate(NO,reduced,(tip.presentationLayer ?: tip).position,panel.frame.size);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)((reduced ? .16 : .32)*NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (token == generation) hide();
    });
}

void comma_cua_cursor_shutdown(void) {
    if (!observer) return;
    comma_cua_cursor_close(0);
    [NSDistributedNotificationCenter.defaultCenter removeObserver:observer];
    [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:observer];
    [watches removeAllObjects];
    Drop(watches);
    watches = nil;
    Drop(observer);
    observer = nil;
    [panel close];
    Drop(panel);
    panel = nil;
    tip = ring = nil;
}

// QuickCuaController.currentFrontmostApp, sampled for each submitted utterance.
static int32_t copyAppName(NSString *bundle, NSString *name, char *out) {
    if (!out || [bundle hasPrefix:@"surf.comma."]) return 0;
    NSString *trimmed = [name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSUInteger used = 0;
    for (NSUInteger i = 0; i < trimmed.length;) {
        NSRange range = [trimmed rangeOfComposedCharacterSequenceAtIndex:i];
        NSData *part = [[trimmed substringWithRange:range] dataUsingEncoding:NSUTF8StringEncoding];
        if (!part || used + part.length > 128) break;
        memcpy(out + used, part.bytes, part.length);
        used += part.length;
        i = NSMaxRange(range);
    }
    return (int32_t)used;
}

int32_t comma_cua_active_app(char *out) {
    @autoreleasepool {
        NSRunningApplication *app = NSWorkspace.sharedWorkspace.frontmostApplication;
        return copyAppName(app.bundleIdentifier, app.localizedName, out);
    }
}
