// Build under ARC and MRC. Keep the panel off the workstation's screen.
#import <Cocoa/Cocoa.h>
#include <unistd.h>

#include <assert.h>

@interface CommaOffscreenPanel : NSPanel
@end
static BOOL visible, flightBeforeOrder;
@implementation CommaOffscreenPanel
- (void)orderFrontRegardless {
    CALayer *cursor = self.contentView.layer.sublayers.firstObject;
    if (!visible) assert(cursor && cursor.opacity == 0);
    flightBeforeOrder = [cursor animationForKey:@"fly"] != nil;
    visible = YES;
}
- (void)orderOut:(id)sender { (void)sender; visible = NO; }
- (BOOL)isVisible { return visible; }
@end

// Intercept distributed posts so the test cannot stop a real session on this Mac.
static int stops;
@interface NSDistributedNotificationCenter (CommaCursorTest)
- (void)recordPost:(NSString *)name object:(NSString *)object userInfo:(NSDictionary *)info deliverImmediately:(BOOL)immediate;
@end
@implementation NSDistributedNotificationCenter (CommaCursorTest)
- (void)recordPost:(NSString *)name object:(NSString *)object userInfo:(NSDictionary *)info deliverImmediately:(BOOL)immediate {
    if ([name isEqualToString:@"com.comma.cua.daemonStopRequested"]) {
        assert(!object && !info && immediate);
        stops++;
    }
}
@end

#define postNotificationName recordPost
#define NSPanel CommaOffscreenPanel
#import "../native/cua_cursor_mac.m"
#undef NSPanel
#undef postNotificationName

static void notify(NSString *name, NSNumber *pid) {
    [observer changed:[NSNotification notificationWithName:name object:nil userInfo:@{@"pid":pid}]];
}

int main(void) {
    @autoreleasepool {
        char app[128];
        assert(copyAppName(nil, @"Mail", NULL) == 0);
        assert(copyAppName(@"surf.comma.desktop", @"Comma", app) == 0);
        assert(copyAppName(nil, @"  ", app) == 0);
        assert(copyAppName(nil, @"  Mail  ", app) == 4 && !memcmp(app, "Mail", 4));
        NSString *prefix = [@"x" stringByPaddingToLength:125 withString:@"x" startingAtIndex:0];
        assert(copyAppName(nil, [prefix stringByAppendingString:@"邮局"], app) == 128);
        assert(copyAppName(nil, [prefix stringByAppendingString:@"👩‍💻"], app) == 125);
        [NSApplication sharedApplication];
        comma_cua_cursor_start();
        comma_cua_cursor_start();
        [CATransaction begin];
        comma_cua_cursor_show();
        if (NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion) show(NO);
        CAKeyframeAnimation *fly = (CAKeyframeAnimation *)[tip animationForKey:@"fly"];
        assert(fly && fly.beginTime == 0 && fly.duration == .56);
        assert(visible && !flightBeforeOrder);
        for (NSString *key in @[@"lean", @"fade"]) {
            CAAnimation *motion = [tip animationForKey:key];
            assert(motion && motion.beginTime == 0);
        }
        __block CGPoint start = tip.position;
        CGPathApplyWithBlock(fly.path, ^(const CGPathElement *element) {
            if (element->type == kCGPathElementMoveToPoint) start = element->points[0];
        });
        assert(CGPointEqualToPoint(start, edge(tip.position, panel.frame.size)));
        assert(CGPointEqualToPoint(CGPathGetCurrentPoint(fly.path), tip.position));
        CAAnimationGroup *land = (CAAnimationGroup *)[ring animationForKey:@"ripple"];
        assert(land && land.beginTime == 0 && land.duration == .56*.82 + .5 && !land.timingFunction);
        CAAnimationGroup *burst = (CAAnimationGroup *)land.animations.firstObject;
        assert(burst.beginTime == .56*.82 && burst.duration == .5 && burst.animations.count == 2);
        assert([burst.fillMode isEqual:kCAFillModeBackwards]);
        for (CAAnimation *part in burst.animations) {
            assert(part.duration == .5 && [part.fillMode isEqual:kCAFillModeBackwards]);
        }
        [CATransaction commit];
        assert(!panel.opaque && panel.ignoresMouseEvents && !panel.hidesOnDeactivate);
        assert(panel.level == NSPopUpMenuWindowLevel + 1);
        CGSize screen = CGSizeMake(1200,800);
        CGPoint center = CGPointMake(600,400);
        assert(edge(center,screen).y < 0 && edge(CGPointMake(1190,400),screen).x > 1200);
        animate(YES,NO,center,screen);
        assert([tip animationForKey:@"fly"].duration == .56 && [ring animationForKey:@"ripple"]);
        animate(NO,NO,center,screen);
        assert([tip animationForKey:@"fly"].duration == .32);
        for (NSString *key in @[@"fly", @"lean", @"fade"]) {
            CAAnimation *motion = [tip animationForKey:key];
            assert(motion && motion.beginTime == 0);
        }
        animate(YES,YES,center,screen);
        assert(![tip animationForKey:@"fly"] && ![ring animationForKey:@"ripple"]);
        assert([tip animationForKey:@"fade"].duration == .16);
        comma_cua_cursor_show();
        assert(visible);
        notify(active,@(INT32_MAX));
        notify(active,@(0));
        notify(active,@(4294967297LL));
        assert(!watches.count && visible);
        NSNumber *own = @(getpid()), *parent = @(getppid());
        notify(active,own);
        notify(active,own);
        notify(active,parent);
        assert(!visible && watches.count == 2);
        notify(idle,parent);
        assert(!visible && watches.count == 1);
        comma_cua_cursor_close(0);
        assert(stops == 0);
        comma_cua_cursor_show();
        assert(!visible && watches.count == 1);
        comma_cua_cursor_close(1);
        assert(stops == 1);
        comma_cua_cursor_show();
        notify(idle,own);
        assert(visible && ![tip animationForKey:@"fly"]);
        comma_cua_cursor_close(1);
        assert(leaving && stops == 2);
        notify(active,own);
        assert(!leaving && !visible);
        notify(idle,own);
        assert(!visible);
        comma_cua_cursor_show();
        comma_cua_cursor_close(0);
        assert(!visible);
        comma_cua_cursor_show();
        assert(visible);
        comma_cua_cursor_shutdown();
        comma_cua_cursor_shutdown();
        assert(stops == 2);
        assert(!panel && !tip && !ring && !observer && !watches);
        [CATransaction flush];
    }
    puts("PASS Quick CUA cursor");
    return 0;
}
