#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// AVFoundation reports some invalid camera settings by raising an
/// Objective-C exception, which Swift cannot catch and which ends the app.
/// This runs a block and turns such an exception into a Swift error instead.
@interface ObjCExceptions : NSObject
+ (BOOL)run:(NS_NOESCAPE void (^)(void))block error:(NSError * _Nullable * _Nullable)error;
@end

NS_ASSUME_NONNULL_END
