#import <UIKit/UIKit.h>
@interface A2RollEntry : NSObject
+ (void)sceneActive;
@end

@interface A2RollLifecycle : NSObject
@end
@implementation A2RollLifecycle
+ (void)load {
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(active:) name:UIApplicationDidBecomeActiveNotification object:nil];
}
+ (void)active:(NSNotification *)notification {
    dispatch_async(dispatch_get_main_queue(), ^{ [A2RollEntry sceneActive]; });
}
@end
