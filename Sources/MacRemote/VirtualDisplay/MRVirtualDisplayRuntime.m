#import "MRVirtualDisplayRuntime.h"

#import <objc/message.h>
#import <objc/runtime.h>

static BOOL MRHasMethod(Class cls, SEL selector, const char *returnType,
                       NSArray<NSString *> *argumentTypes) {
  Method method = class_getInstanceMethod(cls, selector);
  if (method == NULL) return NO;
  NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
  if (signature.numberOfArguments != argumentTypes.count + 2 ||
      strcmp(signature.methodReturnType, returnType) != 0) return NO;
  for (NSUInteger index = 0; index < argumentTypes.count; index++) {
    if (strcmp([signature getArgumentTypeAtIndex:index + 2], argumentTypes[index].UTF8String) != 0) {
      return NO;
    }
  }
  return YES;
}

static void MRSetError(NSError **error, NSInteger code, NSString *message) {
  if (error == NULL) return;
  *error = [NSError errorWithDomain:@"MacRemote.VirtualDisplay" code:code
                           userInfo:@{ NSLocalizedDescriptionKey : message }];
}

static BOOL MRRuntimeSupportsAPI(void) {
  Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
  Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
  Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
  Class displayClass = NSClassFromString(@"CGVirtualDisplay");
  return descriptorClass != Nil && modeClass != Nil && settingsClass != Nil && displayClass != Nil &&
         MRHasMethod(descriptorClass, NSSelectorFromString(@"setName:"), "v", @[ @"@" ]) &&
         MRHasMethod(descriptorClass, NSSelectorFromString(@"setVendorID:"), "v", @[ @"I" ]) &&
         MRHasMethod(descriptorClass, NSSelectorFromString(@"setProductID:"), "v", @[ @"I" ]) &&
         MRHasMethod(descriptorClass, NSSelectorFromString(@"setSerialNum:"), "v", @[ @"I" ]) &&
         MRHasMethod(descriptorClass, NSSelectorFromString(@"setMaxPixelsWide:"), "v", @[ @"I" ]) &&
         MRHasMethod(descriptorClass, NSSelectorFromString(@"setMaxPixelsHigh:"), "v", @[ @"I" ]) &&
         MRHasMethod(descriptorClass, NSSelectorFromString(@"setSizeInMillimeters:"), "v",
                     @[ [NSString stringWithUTF8String:@encode(CGSize)] ]) &&
         MRHasMethod(descriptorClass, NSSelectorFromString(@"setQueue:"), "v", @[ @"@" ]) &&
         MRHasMethod(descriptorClass, NSSelectorFromString(@"setTerminationHandler:"), "v", @[ @"@?" ]) &&
         MRHasMethod(modeClass, NSSelectorFromString(@"initWithWidth:height:refreshRate:"), "@",
                     @[ @"I", @"I", @"d" ]) &&
         MRHasMethod(settingsClass, NSSelectorFromString(@"setHiDPI:"), "v", @[ @"I" ]) &&
         MRHasMethod(settingsClass, NSSelectorFromString(@"setModes:"), "v", @[ @"@" ]) &&
         MRHasMethod(displayClass, NSSelectorFromString(@"initWithDescriptor:"), "@", @[ @"@" ]) &&
         MRHasMethod(displayClass, NSSelectorFromString(@"applySettings:"), "B", @[ @"@" ]) &&
         MRHasMethod(displayClass, NSSelectorFromString(@"displayID"), "I", @[ ]);
}

@interface MRVirtualDisplayHandle ()
@property(nonatomic, strong, nullable) id display;
@end

@implementation MRVirtualDisplayHandle

+ (BOOL)runtimeSupportsExpectedAPI {
  return MRRuntimeSupportsAPI();
}

- (nullable instancetype)initWithWidth:(uint32_t)width
                                height:(uint32_t)height
                                 scale:(uint8_t)scale
                           refreshRate:(uint16_t)refreshRate
                         onTermination:(void (^)(void))onTermination
                                  error:(NSError **)error {
  if (error != NULL) *error = nil;
  self = [super init];
  if (self == nil) return nil;

  Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
  Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
  Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
  Class displayClass = NSClassFromString(@"CGVirtualDisplay");
  SEL modeInitializer = NSSelectorFromString(@"initWithWidth:height:refreshRate:");
  SEL displayInitializer = NSSelectorFromString(@"initWithDescriptor:");
  SEL applySelector = NSSelectorFromString(@"applySettings:");
  if (!MRRuntimeSupportsAPI()) {
    MRSetError(error, 1, NSLocalizedString(@"このmacOSの仮想ディスプレイAPIを利用できません", nil));
    return nil;
  }

  id descriptor = [[descriptorClass alloc] init];
  if (descriptor == nil) {
    MRSetError(error, 2, NSLocalizedString(@"仮想ディスプレイの設定オブジェクトを作成できません", nil));
    return nil;
  }
  ((void (*)(id, SEL, id))objc_msgSend)(descriptor, NSSelectorFromString(@"setName:"), @"macRemote");
  ((void (*)(id, SEL, uint32_t))objc_msgSend)(descriptor, NSSelectorFromString(@"setVendorID:"), 0x4D52);
  ((void (*)(id, SEL, uint32_t))objc_msgSend)(descriptor, NSSelectorFromString(@"setProductID:"), 0x4D520001);
  ((void (*)(id, SEL, uint32_t))objc_msgSend)(descriptor, NSSelectorFromString(@"setSerialNum:"), 1);
  ((void (*)(id, SEL, uint32_t))objc_msgSend)(descriptor, NSSelectorFromString(@"setMaxPixelsWide:"), width);
  ((void (*)(id, SEL, uint32_t))objc_msgSend)(descriptor, NSSelectorFromString(@"setMaxPixelsHigh:"), height);
  ((void (*)(id, SEL, CGSize))objc_msgSend)(
      descriptor, NSSelectorFromString(@"setSizeInMillimeters:"), CGSizeMake(310, 200));
  dispatch_queue_t queue = dispatch_queue_create("com.mtkg.macRemote.virtual-display", DISPATCH_QUEUE_SERIAL);
  ((void (*)(id, SEL, id))objc_msgSend)(descriptor, NSSelectorFromString(@"setQueue:"), queue);
  void (^terminationHandler)(id, id) = ^(id display, id error) {
    (void)display;
    (void)error;
    onTermination();
  };
  ((void (*)(id, SEL, id))objc_msgSend)(descriptor, NSSelectorFromString(@"setTerminationHandler:"), terminationHandler);

  id mode = ((id (*)(id, SEL, uint32_t, uint32_t, double))objc_msgSend)(
      [modeClass alloc], modeInitializer, width / scale, height / scale, (double)refreshRate);
  id settings = [[settingsClass alloc] init];
  if (mode == nil || settings == nil) {
    MRSetError(error, 3, NSLocalizedString(@"仮想ディスプレイのモードを作成できません", nil));
    return nil;
  }
  ((void (*)(id, SEL, uint32_t))objc_msgSend)(settings, NSSelectorFromString(@"setHiDPI:"), scale == 2 ? 1 : 0);
  ((void (*)(id, SEL, id))objc_msgSend)(settings, NSSelectorFromString(@"setModes:"), @[ mode ]);

  self.display = ((id (*)(id, SEL, id))objc_msgSend)(
      [displayClass alloc], displayInitializer, descriptor);
  if (self.display == nil) {
    MRSetError(error, 4, NSLocalizedString(@"仮想ディスプレイを作成できません", nil));
    return nil;
  }
  BOOL applied = ((BOOL (*)(id, SEL, id))objc_msgSend)(self.display, applySelector, settings);
  if (!applied) {
    self.display = nil;
    MRSetError(error, 5, NSLocalizedString(@"仮想ディスプレイの設定を適用できません", nil));
    return nil;
  }
  return self;
}

- (CGDirectDisplayID)displayID {
  if (self.display == nil) return 0;
  SEL selector = NSSelectorFromString(@"displayID");
  if (![self.display respondsToSelector:selector]) return 0;
  return ((CGDirectDisplayID (*)(id, SEL))objc_msgSend)(self.display, selector);
}

- (void)destroy {
  self.display = nil;
}

@end
