#import <Foundation/Foundation.h>

#import "NSFileManager+TB.h"

void appendLog(NSString * errMsg) {
    NSLog(@"%@", errMsg);
}

int main(void) {
    NSAutoreleasePool * pool = [[NSAutoreleasePool alloc] init];
    NSFileManager * fm = [NSFileManager defaultManager];
    NSString * root = [NSTemporaryDirectory() stringByAppendingPathComponent: @"tbReplaceItemTest"];
    [fm removeItemAtPath: root error: nil];
    if (  ! [fm createDirectoryAtPath: root withIntermediateDirectories: YES attributes: nil error: nil]  ) {
        NSLog(@"Could not create %@", root);
        return 1;
    }

    NSString * dest = [root stringByAppendingPathComponent: @"Tunnelblick.app"];
    NSString * marker = [dest stringByAppendingPathComponent: @"keep"];
    if (  ! [fm createDirectoryAtPath: dest withIntermediateDirectories: YES attributes: nil error: nil]  ) {
        NSLog(@"Could not create dest");
        return 1;
    }
    if (  ! [@"keep" writeToFile: marker atomically: YES encoding: NSUTF8StringEncoding error: nil]  ) {
        NSLog(@"Could not write marker");
        return 1;
    }

    NSString * missingSource = [root stringByAppendingPathComponent: @"missing.app"];
    BOOL ok = [fm tbReplaceItemAtPath: dest withCopyOfItemAtPath: missingSource];
    BOOL destStillThere = [fm fileExistsAtPath: marker];

    NSLog(@"replace returned %d; dest marker exists %d", ok, destStillThere);
    if (  ok  ) {
        NSLog(@"FAIL: replace of missing source succeeded");
        [fm removeItemAtPath: root error: nil];
        [pool drain];
        return 1;
    }
    if (  ! destStillThere  ) {
        NSLog(@"FAIL: dest was removed when the copy failed");
        [fm removeItemAtPath: root error: nil];
        [pool drain];
        return 1;
    }

    NSString * source = [root stringByAppendingPathComponent: @"source.app"];
    NSString * sourceMarker = [source stringByAppendingPathComponent: @"new"];
    if (  ! [fm createDirectoryAtPath: source withIntermediateDirectories: YES attributes: nil error: nil]  ) {
        NSLog(@"Could not create source");
        return 1;
    }
    if (  ! [@"new" writeToFile: sourceMarker atomically: YES encoding: NSUTF8StringEncoding error: nil]  ) {
        NSLog(@"Could not write source marker");
        return 1;
    }
    if (  ! [fm tbReplaceItemAtPath: dest withCopyOfItemAtPath: source]  ) {
        NSLog(@"FAIL: replace of an existing dest failed");
        [fm removeItemAtPath: root error: nil];
        [pool drain];
        return 1;
    }
    if (  [fm fileExistsAtPath: marker]  ) {
        NSLog(@"FAIL: dest still has the old marker");
        [fm removeItemAtPath: root error: nil];
        [pool drain];
        return 1;
    }
    if (  ! [fm fileExistsAtPath: [dest stringByAppendingPathComponent: @"new"]]  ) {
        NSLog(@"FAIL: dest does not have the new marker");
        [fm removeItemAtPath: root error: nil];
        [pool drain];
        return 1;
    }

    [fm removeItemAtPath: root error: nil];
    [pool drain];
    NSLog(@"PASS");
    return 0;
}
