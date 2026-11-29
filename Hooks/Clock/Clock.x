#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "SpatialClockObstacleTracker.h"
#import "SpatialClockSettings.h"
#import "SpatialLiquidClockView.h"
#import "../../Shared/LGGlassKit.h"
#import "../../Shared/LGSharedSupport.h"

extern BOOL LG_prefBool(NSString *key, BOOL fallback);
extern CGFloat LG_prefFloat(NSString *key, CGFloat fallback);
extern NSString *LG_prefString(NSString *key, NSString *fallback);

static void *kLGClockViewKey = &kLGClockViewKey;
static void *kLGClockSourceLabelKey = &kLGClockSourceLabelKey;
static void *kLGClockSourceAlphaKey = &kLGClockSourceAlphaKey;
static void *kLGClockVisibleSourceViewKey = &kLGClockVisibleSourceViewKey;
static void *kLGClockVisibleSourceAlphaKey = &kLGClockVisibleSourceAlphaKey;
static void *kLGClockVisibleSourceLayerOpacityKey = &kLGClockVisibleSourceLayerOpacityKey;
static void *kLGClockVisibleSourceHiddenKey = &kLGClockVisibleSourceHiddenKey;
static void *kLGClockApplyingDateKey = &kLGClockApplyingDateKey;
static void *kLGClockOriginalDateKey = &kLGClockOriginalDateKey;
static void *kLGPadDateHeaderKey = &kLGPadDateHeaderKey;
static void *kLGPadDateSourcesKey = &kLGPadDateSourcesKey;
static NSHashTable<UIView *> *sLGClockHosts;
static __weak UIView *sLGClockActiveHost;
static BOOL sLGClockPasscodeVisible;

@interface CSCoverSheetView : UIView
@end

@interface CSCombinedListViewController : UIViewController
@end

@interface NCNotificationListView : UIScrollView
@end

@interface NCNotificationListCell : UIView
@end

@interface NCNotificationListHeaderTitleView : UIView
@end

@interface CSProminentSubtitleDateView : UIView
@end

@interface MRUArtworkView : UIView
@end

void LGScheduleClockRecoveryRefreshForPresentationChange(void) {
    [[SpatialClockObstacleTracker sharedTracker] notifyObstacleMoved];
}

static BOOL LGClockEnabled(void) {
    return lgHostEnabled(@"Clock");
}

static BOOL LGClockLooksLikeTime(NSString *text) {
    if (text.length < 3 || text.length > 8) return NO;
    NSCharacterSet *digits = NSCharacterSet.decimalDigitCharacterSet;
    BOOL hasDigit = NO;
    BOOL hasSeparator = NO;
    for (NSUInteger index = 0; index < text.length; index++) {
        unichar character = [text characterAtIndex:index];
        if ([digits characterIsMember:character]) hasDigit = YES;
        else if (character == ':' || character == '.') hasSeparator = YES;
        else if (![[NSCharacterSet whitespaceCharacterSet] characterIsMember:character]) return NO;
    }
    return hasDigit && hasSeparator;
}

static void LGClockCollectLabels(UIView *view, NSMutableArray<UILabel *> *labels) {
    if ([view isKindOfClass:UILabel.class]) [labels addObject:(UILabel *)view];
    for (UIView *subview in view.subviews) LGClockCollectLabels(subview, labels);
}

static UILabel *LGClockSourceLabel(UIView *host) {
    NSMutableArray<UILabel *> *labels = [NSMutableArray array];
    LGClockCollectLabels(host, labels);
    UILabel *best = nil;
    for (UILabel *label in labels) {
        NSString *text = label.text.length ? label.text : label.attributedText.string;
        if (!LGClockLooksLikeTime(text)) continue;
        if (!best || label.font.pointSize > best.font.pointSize) best = label;
    }
    return best;
}

static UIView *LGClockVisibleSourceViewForLabel(UILabel *label) {
    if (!label) return nil;
    for (UIView *view = label; view; view = view.superview) {
        if ([NSStringFromClass(view.class) isEqualToString:@"SBUILegibilityLabel"])
            return view;
    }
    return label;
}

static UIView *LGClockContainerForHost(UIView *host) {
    if ([NSStringFromClass(host.class) isEqualToString:@"CSProminentTimeView"]) {
        for (UIView *view = host.superview; view; view = view.superview) {
            if ([NSStringFromClass(view.class) isEqualToString:@"CSProminentDisplayView"])
                return view;
        }
    }
    UIView *container = host.superview;
    while (container.superview && ![container.superview isKindOfClass:UIWindow.class]) {
        NSString *name = NSStringFromClass(container.class);
        if ([name containsString:@"CoverSheet"] || [name containsString:@"DashBoard"]) break;
        container = container.superview;
    }
    return container ?: host.superview;
}

static BOOL LGClockIsPad(void) {
    return UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
}

// Use an independent tablet-sized clock canvas, not the legacy phone-sized time slot.
static void LGClockRestorePadDates(UIView *host) {
    NSArray<NSDictionary *> *saved = objc_getAssociatedObject(host, kLGPadDateSourcesKey);
    for (NSDictionary *entry in saved) {
        UIView *view = entry[@"view"];
        view.alpha = [entry[@"alpha"] doubleValue];
    }
    UIView *header = objc_getAssociatedObject(host, kLGPadDateHeaderKey);
    [header removeFromSuperview];
    objc_setAssociatedObject(host, kLGPadDateHeaderKey, nil, OBJC_ASSOCIATION_ASSIGN);
    objc_setAssociatedObject(host, kLGPadDateSourcesKey, nil, OBJC_ASSOCIATION_ASSIGN);
}

static CGRect LGClockPadFrame(UIView *host, UIView *container, UILabel *source) {
    CGRect native = [container convertRect:source.bounds fromView:source];
    CGRect bounds = container.bounds;
    CGFloat w = CGRectGetWidth(bounds), h = CGRectGetHeight(bounds);
    if (CGRectIsEmpty(native) || w < 200.0 || h < 240.0) return CGRectZero;

    UIView *header = objc_getAssociatedObject(host, kLGPadDateHeaderKey);
    NSArray<NSDictionary *> *old = objc_getAssociatedObject(host, kLGPadDateSourcesKey);
    NSMutableArray<UILabel *> *labels = [NSMutableArray array];
    LGClockCollectLabels(container.window ?: container, labels);
    NSMutableArray<UILabel *> *dates = [NSMutableArray array];
    UIView *sourceGroup = LGClockVisibleSourceViewForLabel(source);
    for (UILabel *label in labels) {
        if (label == source || label.hidden || (header && [label isDescendantOfView:header])) continue;
        NSString *value = label.text.length ? label.text : label.attributedText.string;
        if (value.length < 3 || LGClockLooksLikeTime(value) || label.font.pointSize > 42.0) continue;
        UIView *group = LGClockVisibleSourceViewForLabel(label);
        if (group == sourceGroup) group = label;
        BOOL wasHiddenByUs = NO;
        for (NSDictionary *entry in old) if (entry[@"view"] == group) { wasHiddenByUs = YES; break; }
        if (!wasHiddenByUs && (label.alpha < 0.05 || group.alpha < 0.05)) continue;
        BOOL visible = YES;
        for (UIView *ancestor = label.superview; ancestor; ancestor = ancestor.superview) {
            if (ancestor == group && wasHiddenByUs) continue;
            if (ancestor.hidden || ancestor.alpha < 0.05) { visible = NO; break; }
        }
        if (!visible) continue;
        CGRect rect = [container convertRect:label.bounds fromView:label];
        if (CGRectGetWidth(rect) < 25.0 || CGRectGetHeight(rect) < 8.0) continue;
        if (fabs(CGRectGetMidX(rect) - CGRectGetMidX(native)) > MAX(100.0, w * 0.14)) continue;
        if (CGRectGetMinY(rect) < CGRectGetMidY(native) ||
            CGRectGetMinY(rect) > CGRectGetMaxY(native) + 100.0) continue;
        [dates addObject:label];
    }
    [dates sortUsingComparator:^NSComparisonResult(UILabel *a, UILabel *b) {
        CGFloat ay = CGRectGetMinY([container convertRect:a.bounds fromView:a]);
        CGFloat by = CGRectGetMinY([container convertRect:b.bounds fromView:b]);
        if (ay < by - 2.0) return NSOrderedAscending;
        if (ay > by + 2.0) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    BOOL landscape = w > h;
    CGFloat width = MIN(w - 32.0, w * (landscape ? 0.64 : 0.84));
    CGFloat x = CGRectGetMidX(bounds) - width * 0.5;
    CGFloat top = MAX(CGRectGetMinY(bounds) + 52.0, CGRectGetMinY(native) + 4.0);
    NSMutableArray<NSDictionary *> *saved = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSMutableArray<UILabel *> *copies = [NSMutableArray array];
    CGFloat dateHeight = 0.0;
    for (UILabel *label in dates) {
        NSString *value = label.text.length ? label.text : label.attributedText.string;
        if (!value.length) continue;
        UIView *group = LGClockVisibleSourceViewForLabel(label);
        if (group == sourceGroup) group = label;
        BOOL found = NO;
        for (NSDictionary *entry in saved) if (entry[@"view"] == group) { found = YES; break; }
        if (!found) {
            NSNumber *alpha = @(group.alpha);
            for (NSDictionary *entry in old) if (entry[@"view"] == group) { alpha = entry[@"alpha"]; break; }
            [saved addObject:@{@"view":group, @"alpha":alpha}];
        }
        if ([seen containsObject:value]) continue;
        if (copies.count >= 2) break;
        [seen addObject:value];
        UILabel *copy = [[UILabel alloc] initWithFrame:CGRectZero];
        copy.text = value;
        copy.font = label.font ?: [UIFont systemFontOfSize:18.0];
        copy.textColor = UIColor.whiteColor;
        copy.textAlignment = NSTextAlignmentCenter;
        copy.userInteractionEnabled = NO;
        CGFloat lineHeight = ceil(copy.font.lineHeight) + 2.0;
        copy.frame = CGRectMake(0.0, dateHeight, width, lineHeight);
        dateHeight += lineHeight;
        [copies addObject:copy];
    }
    for (NSDictionary *entry in old) {
        BOOL keep = NO;
        for (NSDictionary *next in saved) if (entry[@"view"] == next[@"view"]) { keep = YES; break; }
        if (!keep) ((UIView *)entry[@"view"]).alpha = [entry[@"alpha"] doubleValue];
    }
    if (copies.count) {
        if (!header) {
            header = [[UIView alloc] initWithFrame:CGRectZero];
            header.userInteractionEnabled = NO;
            objc_setAssociatedObject(host, kLGPadDateHeaderKey, header, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (header.superview != container) [container addSubview:header];
        header.frame = CGRectMake(x, top, width, dateHeight);
        [header.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
        for (UILabel *copy in copies) [header addSubview:copy];
        for (NSDictionary *entry in saved) ((UIView *)entry[@"view"]).alpha = 0.0;
        objc_setAssociatedObject(host, kLGPadDateSourcesKey, saved, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        header.hidden = sLGClockPasscodeVisible;
        top += dateHeight + 8.0;
    } else {
        LGClockRestorePadDates(host);
        // If private date labels are not recognizable, keep them visible and
        // start below their original slot instead of covering them.
        top = MAX(top, CGRectGetMaxY(native) + 70.0);
    }
    CGFloat height = MIN(h * (landscape ? 0.47 : 0.36), CGRectGetMaxY(bounds) - top - 24.0);
    if (height < 80.0) return CGRectZero;
    return CGRectMake(x, top, width, height);
}

static CGRect LGClockFrameInContainer(UIView *host, UIView *container) {
    CGRect hostFrame = [container convertRect:host.bounds fromView:host];
    CGFloat top = CGRectGetMinY(hostFrame);
    CGFloat width = CGRectGetWidth(container.bounds);
    CGFloat height = MIN(360.0, MAX(80.0, CGRectGetHeight(container.bounds) - top));
    return CGRectMake(0.0, top, width, height);
}

static void LGClockRestoreSource(UIView *host) {
    UILabel *source = objc_getAssociatedObject(host, kLGClockSourceLabelKey);
    NSNumber *alpha = objc_getAssociatedObject(source, kLGClockSourceAlphaKey);
    if (source && alpha) source.alpha = alpha.doubleValue;
    if (source) objc_setAssociatedObject(source, kLGClockSourceAlphaKey, nil, OBJC_ASSOCIATION_ASSIGN);
    objc_setAssociatedObject(host, kLGClockSourceLabelKey, nil, OBJC_ASSOCIATION_ASSIGN);

    UIView *visible = objc_getAssociatedObject(host, kLGClockVisibleSourceViewKey);
    NSNumber *visibleAlpha = objc_getAssociatedObject(host, kLGClockVisibleSourceAlphaKey);
    NSNumber *visibleOpacity = objc_getAssociatedObject(host, kLGClockVisibleSourceLayerOpacityKey);
    NSNumber *visibleHidden = objc_getAssociatedObject(host, kLGClockVisibleSourceHiddenKey);
    if (visible) {
        visible.alpha = visibleAlpha ? visibleAlpha.doubleValue : 1.0;
        visible.layer.opacity = visibleOpacity ? visibleOpacity.floatValue : 1.0f;
        visible.hidden = visibleHidden ? visibleHidden.boolValue : NO;
    }
    objc_setAssociatedObject(host, kLGClockVisibleSourceViewKey, nil, OBJC_ASSOCIATION_ASSIGN);
    objc_setAssociatedObject(host, kLGClockVisibleSourceAlphaKey, nil, OBJC_ASSOCIATION_ASSIGN);
    objc_setAssociatedObject(host, kLGClockVisibleSourceLayerOpacityKey, nil, OBJC_ASSOCIATION_ASSIGN);
    objc_setAssociatedObject(host, kLGClockVisibleSourceHiddenKey, nil, OBJC_ASSOCIATION_ASSIGN);
}

static void LGClockApplyPasscodeVisibility(SpatialLiquidClockView *clock) {
    if (!clock) return;
    clock.hidden = sLGClockPasscodeVisible;
    clock.alpha = sLGClockPasscodeVisible ? 0.0 : 1.0;
}

void LGClockSetPasscodeVisible(BOOL visible) {
    sLGClockPasscodeVisible = visible;
    for (UIView *host in sLGClockHosts.allObjects) {
        LGClockApplyPasscodeVisibility(objc_getAssociatedObject(host, kLGClockViewKey));
        UIView *dateHeader = objc_getAssociatedObject(host, kLGPadDateHeaderKey);
        dateHeader.hidden = visible;
    }
}

static void LGClockRemove(UIView *host) {
    if (!host) return;
    SpatialLiquidClockView *clock = objc_getAssociatedObject(host, kLGClockViewKey);
    if ([SpatialClockObstacleTracker sharedTracker].clockView == clock) {
        SpatialClockObstacleTracker *tracker = [SpatialClockObstacleTracker sharedTracker];
        tracker.isSuspended = YES;
        tracker.clockView = nil;
        tracker.containerView = nil;
        tracker.dateView = nil;
    }
    [clock removeFromSuperview];
    objc_setAssociatedObject(host, kLGClockViewKey, nil, OBJC_ASSOCIATION_ASSIGN);
    LGClockRestoreSource(host);
    LGClockRestorePadDates(host);
    if (sLGClockActiveHost == host) sLGClockActiveHost = nil;
}

static NSInteger LGClockHostPriority(UIView *host) {
    return [NSStringFromClass(host.class) isEqualToString:@"CSProminentTimeView"] ? 2 : 1;
}

static void LGClockApplyPreferences(SpatialLiquidClockView *clock) {
    SpatialClockSettings *settings = [SpatialClockSettings sharedSettings];
    settings.blurRadius = LG_prefFloat(@"Clock.Blur", 2.0);
    settings.bezelWidth = LG_prefFloat(@"Clock.BezelWidth", 12.0);
    settings.refractionAmount = LG_prefFloat(@"Clock.RefractionScale", 1.6);
    settings.refractionIndex = LG_prefFloat(@"Clock.RefractiveIndex", 1.6);
    [clock applySettings:settings];
    clock.userScale = LG_prefFloat(@"Clock.VariableFont.SizeScale", 1.4);
    clock.userWeight = LG_prefFloat(@"Clock.VariableFont.Weight", 750.0);
    clock.userSoftness = LG_prefFloat(@"Clock.VariableFont.Softness", 56.0);
}

static void LGClockUpdateHost(UIView *host) {
    if (!host.window || !LGClockEnabled()) {
        LGClockRemove(host);
        return;
    }
    UILabel *source = LGClockSourceLabel(host);
    if (!source) {
        if (objc_getAssociatedObject(host, kLGClockViewKey)) LGClockRemove(host);
        return;
    }
    UIView *container = LGClockContainerForHost(host);
    if (!container) return;
    BOOL pad = LGClockIsPad();
    if (sLGClockActiveHost != host) {
        if (sLGClockActiveHost.window &&
            LGClockHostPriority(sLGClockActiveHost) >= LGClockHostPriority(host)) return;
        LGClockRemove(sLGClockActiveHost);
        sLGClockActiveHost = host;
    }
    CGRect nativeFrame = pad ? LGClockPadFrame(host, container, source)
                             : LGClockFrameInContainer(host, container);
    if (CGRectIsEmpty(nativeFrame)) {
        LGClockRemove(host);
        return;
    }
    SpatialLiquidClockView *clock = objc_getAssociatedObject(host, kLGClockViewKey);
    if (!clock) {
        clock = [[SpatialLiquidClockView alloc] initWithFrame:nativeFrame];
        clock.autoresizingMask = pad ? UIViewAutoresizingNone : UIViewAutoresizingFlexibleWidth;
        clock.clipsToBounds = pad;
        clock.isLiveOnScreen = YES;
        [container addSubview:clock];
        objc_setAssociatedObject(host, kLGClockViewKey, clock, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [sLGClockHosts addObject:host];
    } else if (clock.superview != container) {
        [clock removeFromSuperview];
        [container addSubview:clock];
    }

    if (!pad) {
        container.clipsToBounds = NO;
        container.layer.masksToBounds = NO;
    }
    CGRect targetFrame = nativeFrame;
    if (!pad && !CGRectIsEmpty(clock.frame)) targetFrame.origin.y = clock.frame.origin.y;
    if (!CGRectEqualToRect(clock.frame, targetFrame)) clock.frame = targetFrame;
    NSString *time = source.text.length ? source.text : source.attributedText.string;
    if (LGClockLooksLikeTime(time)) clock.timeString = time;
    LGClockApplyPreferences(clock);
    [clock updateClock];
    // Never hide the real time before the replacement has a valid glyph layout.
    if (pad && clock.currentContentHeight <= 0.0) {
        LGClockRemove(host);
        return;
    }

    UILabel *oldSource = objc_getAssociatedObject(host, kLGClockSourceLabelKey);
    if (oldSource != source) {
        LGClockRestoreSource(host);
        objc_setAssociatedObject(source, kLGClockSourceAlphaKey, @(source.alpha), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(host, kLGClockSourceLabelKey, source, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        UIView *visible = LGClockVisibleSourceViewForLabel(source);
        if (visible && visible != source) {
            objc_setAssociatedObject(host, kLGClockVisibleSourceViewKey, visible,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(host, kLGClockVisibleSourceAlphaKey, @(visible.alpha),
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(host, kLGClockVisibleSourceLayerOpacityKey,
                                     @(visible.layer.opacity), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(host, kLGClockVisibleSourceHiddenKey, @(visible.hidden),
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    source.alpha = 0.0;
    UIView *visible = objc_getAssociatedObject(host, kLGClockVisibleSourceViewKey);
    if (visible && visible != source) {
        // Hiding the whole legacy legibility view can change iPad layout.
        if (!pad) visible.hidden = YES;
        visible.alpha = 0.0;
        visible.layer.opacity = 0.0;
    }
    LGClockApplyPasscodeVisibility(clock);

    SpatialClockObstacleTracker *tracker = [SpatialClockObstacleTracker sharedTracker];
    tracker.clockView = clock;
    tracker.containerView = container;
    tracker.isSuspended = NO;
    [tracker notifyObstacleMoved];
}

static BOOL LGClockIsDateLabel(UILabel *label) {
    for (UIView *view = label; view; view = view.superview) {
        NSString *name = NSStringFromClass(view.class);
        if ([name containsString:@"SubtitleDateView"] ||
            [name isEqualToString:@"SBFLockScreenDateSubtitleDateView"]) return YES;
    }
    return NO;
}

static NSString *LGClockDateText(void) {
    static NSDateFormatter *formatter;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ formatter = [NSDateFormatter new]; });
    formatter.locale = NSLocale.autoupdatingCurrentLocale;
    formatter.timeZone = NSTimeZone.localTimeZone;
    NSString *format = LG_prefString(@"Lockscreen.Clock.DateFormat.Format", @"");
    formatter.dateFormat = format.length ? format : [NSDateFormatter dateFormatFromTemplate:@"EEE d MMM"
                                                                          options:0
                                                                           locale:formatter.locale];
    return [formatter stringFromDate:NSDate.date];
}

static void LGClockUpdateDateLabel(UILabel *label) {
    // Keep the native iPad date untouched; legacy subtitle views may contain
    // separate date/time/legibility labels which must not all be rewritten.
    if (LGClockIsPad() || !LGClockIsDateLabel(label)) return;
    SpatialClockObstacleTracker *tracker = [SpatialClockObstacleTracker sharedTracker];
    tracker.dateView = label.superview ?: label;
    if (!LG_prefBool(@"Lockscreen.Clock.DateFormat.Enabled", YES)) {
        NSString *original = objc_getAssociatedObject(label, kLGClockOriginalDateKey);
        if (original.length && ![label.text isEqualToString:original]) {
            objc_setAssociatedObject(label, kLGClockApplyingDateKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            label.text = original;
            objc_setAssociatedObject(label, kLGClockApplyingDateKey, nil, OBJC_ASSOCIATION_ASSIGN);
        }
        return;
    }
    if (!objc_getAssociatedObject(label, kLGClockOriginalDateKey) && label.text.length) {
        objc_setAssociatedObject(label, kLGClockOriginalDateKey, label.text, OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
    objc_setAssociatedObject(label, kLGClockApplyingDateKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSString *dateText = LGClockDateText();
    if (![label.text isEqualToString:dateText]) label.text = dateText;
    objc_setAssociatedObject(label, kLGClockApplyingDateKey, nil, OBJC_ASSOCIATION_ASSIGN);
}

static void LGClockRegisterObstacle(UIView *view) {
    if (view.window) [[SpatialClockObstacleTracker sharedTracker] registerObstacleView:view];
    else [[SpatialClockObstacleTracker sharedTracker] unregisterObstacleView:view];
}

%group LGClock26Hooks

%hook CSProminentTimeView
- (void)didMoveToWindow { %orig; LGClockUpdateHost((UIView *)self); }
- (void)layoutSubviews { %orig; LGClockUpdateHost((UIView *)self); }
%end

%hook SBFLockScreenDateView
- (void)didMoveToWindow { %orig; LGClockUpdateHost((UIView *)self); }
- (void)layoutSubviews { %orig; LGClockUpdateHost((UIView *)self); }
%end

%hook UILabel
- (void)setText:(NSString *)text {
    %orig;
    if (objc_getAssociatedObject(self, kLGClockApplyingDateKey)) return;
    LGClockUpdateDateLabel((UILabel *)self);
    if (LGClockLooksLikeTime(text)) {
        for (UIView *host in sLGClockHosts.allObjects) {
            if ([(UIView *)self isDescendantOfView:host]) LGClockUpdateHost(host);
        }
    }
}
%end

%hook PLPlatterView
- (void)didMoveToWindow { %orig; LGClockRegisterObstacle((UIView *)self); }
- (void)layoutSubviews { %orig; LGClockRegisterObstacle((UIView *)self); }
%end

%hook NCNotificationShortLookView
- (void)didMoveToWindow { %orig; LGClockRegisterObstacle((UIView *)self); }
- (void)layoutSubviews { %orig; LGClockRegisterObstacle((UIView *)self); }
%end

%hook NCNotificationLongLookView
- (void)didMoveToWindow { %orig; LGClockRegisterObstacle((UIView *)self); }
- (void)layoutSubviews { %orig; LGClockRegisterObstacle((UIView *)self); }
%end

%hook NCNotificationListSectionRevealHintView
- (void)didMoveToWindow { %orig; LGClockRegisterObstacle((UIView *)self); }
- (void)layoutSubviews { %orig; LGClockRegisterObstacle((UIView *)self); }
%end

%hook NCNotificationListCell
- (void)didMoveToWindow { %orig; LGClockRegisterObstacle((UIView *)self); }
- (void)layoutSubviews { %orig; LGClockRegisterObstacle((UIView *)self); }
%end

%hook NCNotificationListHeaderTitleView
- (void)didMoveToWindow { %orig; LGClockRegisterObstacle((UIView *)self); }
- (void)layoutSubviews { %orig; LGClockRegisterObstacle((UIView *)self); }
%end

%hook MRUArtworkView
- (void)didMoveToWindow { %orig; LGClockRegisterObstacle((UIView *)self); }
- (void)layoutSubviews { %orig; LGClockRegisterObstacle((UIView *)self); }
%end

%hook CSProminentSubtitleDateView
- (void)didMoveToWindow {
    %orig;
    if (((UIView *)self).window) {
        [SpatialClockObstacleTracker sharedTracker].dateView = (UIView *)self;
        [[SpatialClockObstacleTracker sharedTracker] notifyObstacleMoved];
    }
}
- (void)layoutSubviews {
    %orig;
    if (((UIView *)self).window) {
        [SpatialClockObstacleTracker sharedTracker].dateView = (UIView *)self;
    }
}
%end

%hook CSCoverSheetView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *result = %orig(point, event);
    if (result) {
        [[SpatialClockObstacleTracker sharedTracker] wakeTracker];
    }
    return result;
}

- (void)layoutSubviews {
    %orig;
    if (![SpatialClockObstacleTracker sharedTracker].containerView) {
        [SpatialClockObstacleTracker sharedTracker].containerView = (UIView *)self;
    }
    [[SpatialClockObstacleTracker sharedTracker] wakeTracker];
}
%end

%hook CSCombinedListViewController
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    [[SpatialClockObstacleTracker sharedTracker] wakeTracker];
    [[SpatialClockObstacleTracker sharedTracker] checkObstacleVisibilityNow];
}

- (void)viewDidLayoutSubviews {
    %orig;
    [[SpatialClockObstacleTracker sharedTracker] wakeTracker];
    [[SpatialClockObstacleTracker sharedTracker] checkObstacleVisibilityNow];
}
%end

%hook NCNotificationListView
- (void)didMoveToWindow {
    %orig;
    if (((UIView *)self).window) {
        [[SpatialClockObstacleTracker sharedTracker] wakeTracker];
        [[SpatialClockObstacleTracker sharedTracker] checkObstacleVisibilityNow];
    }
}

- (void)setContentOffset:(CGPoint)offset {
    %orig(offset);
    [[SpatialClockObstacleTracker sharedTracker] wakeTracker];
}

- (void)_scrollViewWillBeginDragging {
    %orig;
    [[SpatialClockObstacleTracker sharedTracker] wakeTracker];
    [[SpatialClockObstacleTracker sharedTracker] checkObstacleVisibilityNow];
}

- (void)_scrollViewDidEndDraggingWithDeceleration:(BOOL)decelerating {
    %orig;
    [[SpatialClockObstacleTracker sharedTracker] wakeTracker];
    [[SpatialClockObstacleTracker sharedTracker] checkObstacleVisibilityNow];
}

- (void)_scrollViewDidEndDecelerating {
    %orig;
    [[SpatialClockObstacleTracker sharedTracker] wakeTracker];
    [[SpatialClockObstacleTracker sharedTracker] checkObstacleVisibilityNow];
}
%end

%hook PBUIPosterFloatingView
- (void)layoutSubviews {
    %orig;
    SpatialLiquidClockView *clock = [SpatialClockObstacleTracker sharedTracker].clockView;
    UIView *view = (UIView *)self;
    if (clock && view.superview == clock.superview) view.layer.zPosition = clock.layer.zPosition + 1.0;
}
%end

%end

%ctor {
    if (!LGIsSpringBoardProcess()) return;
    sLGClockHosts = [NSHashTable weakObjectsHashTable];
    %init(LGClock26Hooks);
    lgObservePreferenceReload(^{
        for (UIView *host in sLGClockHosts.allObjects) LGClockUpdateHost(host);
    });
}
