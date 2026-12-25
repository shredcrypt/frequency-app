// Builds Frequency's icon in macOS's icon store (IconServices) right after install.
// Notification Center only reads icons that are already built; apps copied into /Applications by a
// script (not the Finder) never get theirs built, so notifications showed a blank placeholder.
#import <AppKit/AppKit.h>
#import <dlfcn.h>
#import <objc/message.h>

int main(int argc, char **argv) {
    @autoreleasepool {
        NSString *bundleID = argc > 1 ? [NSString stringWithUTF8String:argv[1]] : @"local.frequency.app";
        if (!dlopen("/System/Library/PrivateFrameworks/IconServices.framework/IconServices", RTLD_NOW)) { puts("IconServices unavailable"); return 1; }
        Class ISIcon = NSClassFromString(@"ISIcon"), ISDesc = NSClassFromString(@"ISImageDescriptor");
        id icon = ((id(*)(id, SEL, id))objc_msgSend)([ISIcon alloc], @selector(initWithBundleIdentifier:), bundleID);
        NSMutableArray *descs = [NSMutableArray array];
        for (NSNumber *size in @[@16, @20, @24, @32, @40, @48, @64, @128, @256, @512])
            for (NSNumber *scale in @[@1, @2])
                [descs addObject:((id(*)(id, SEL, CGSize, CGFloat))objc_msgSend)([ISDesc alloc], @selector(initWithSize:scale:),
                                                                                  CGSizeMake(size.doubleValue, size.doubleValue), scale.doubleValue)];
        // One size at a time: the all-at-once call (prepareImagesForImageDescriptors:) leaves some sizes as blank
        // placeholders, and a notification that needs one of those shows no icon.
        int missing = 0;
        for (id d in descs) {
            id img = ((id(*)(id, SEL, id))objc_msgSend)(icon, @selector(prepareImageForDescriptor:), d);
            if (!img || [[img valueForKey:@"placeholder"] boolValue]) missing++;
        }
        printf(missing ? "icon store: %d sizes still missing\n" : "icon store: icon ready\n", missing);
        return missing ? 2 : 0;
    }
}
