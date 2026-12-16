#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface MRVirtualDisplayHandle : NSObject

@property(nonatomic, readonly) CGDirectDisplayID displayID;

+ (BOOL)runtimeSupportsExpectedAPI;

- (nullable instancetype)initWithWidth:(uint32_t)width
                                height:(uint32_t)height
                                 scale:(uint8_t)scale
                           refreshRate:(uint16_t)refreshRate
                         onTermination:(void (^)(void))onTermination
                                  error:(NSError * _Nullable __autoreleasing *)error
    __attribute__((swift_error(none)));

- (void)destroy;

@end

NS_ASSUME_NONNULL_END
