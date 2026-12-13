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
/// Ask the JS watchdog to re-listen + reset sessions (suspension
/// killed the socket while the engine thread survived).
+ (void)requestRestart;
@end

NS_ASSUME_NONNULL_END
