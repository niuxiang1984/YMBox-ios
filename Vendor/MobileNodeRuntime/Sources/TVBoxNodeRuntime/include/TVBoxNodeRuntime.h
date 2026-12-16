#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// One embedded Node engine per app process. Provider code runs in V8 workers.
@interface TVBoxNodeRuntime : NSObject
+ (void)startWithScript:(NSString *)script
       assetsDirectory:(NSString *)assetsDirectory
      runtimeDirectory:(NSString *)directory
       configDirectory:(NSString *)configDirectory
         configuration:(NSString *)configuration
    NS_SWIFT_NAME(start(script:assetsDirectory:runtimeDirectory:configDirectory:configuration:));
+ (nullable NSString *)listeningURL;
+ (nullable NSString *)startupError;
/// Ask the JS side to rebuild only the listening sockets
/// (suspension killed them while the engine thread survived);
/// sessions and bundle state stay resident.
+ (void)requestRestart;
/// Queue a lifecycle command for the JS gateway:
/// @"suspend" (idle background: close listeners, keep state),
/// @"resume" (foreground: re-listen same objects/port), or
/// @"repair" (listener dead under a surviving process).
/// Delivered in order via the bridge; the HTTP channel itself
/// may be down, so this never travels over loopback.
+ (void)requestLifecycle:(NSString *)command;
@end

NS_ASSUME_NONNULL_END
