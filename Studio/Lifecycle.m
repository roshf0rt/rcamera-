#import <UIKit/UIKit.h>
@interface YCStudioEntry : NSObject
+ (void)sceneActive;
@end

@interface YCStudioLifecycle : NSObject
@end
@implementation YCStudioLifecycle
+ (void)load {
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(active:) name:UIApplicationDidBecomeActiveNotification object:nil];
}
+ (void)active:(NSNotification *)notification {
    dispatch_async(dispatch_get_main_queue(), ^{ [YCStudioEntry sceneActive]; });
}
@end
