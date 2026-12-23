#import <Foundation/Foundation.h>
#import <stdio.h>
#import <string.h>
#import <unistd.h>

#import "defines.h"

// Models updateTunnelblickdPlist restore after INSTALLER_REPLACE_DAEMON fails.
// The backup is L_AS_T_TB_OLD, not /Applications/Tunnelblick-old.app.

static BOOL writeMarker(NSString * dir, NSString * text) {
    [[NSFileManager defaultManager] createDirectoryAtPath: dir
                              withIntermediateDirectories: YES
                                               attributes: nil
                                                    error: nil];
    NSString * marker = [dir stringByAppendingPathComponent: @"version"];
    return [text writeToFile: marker atomically: YES encoding: NSUTF8StringEncoding error: nil];
}

static NSString * readMarker(NSString * dir) {
    NSString * marker = [dir stringByAppendingPathComponent: @"version"];
    return [NSString stringWithContentsOfFile: marker encoding: NSUTF8StringEncoding error: nil];
}

static BOOL restoreWrongPath(NSString * applicationsApp, NSString * applicationsOld) {
    [[NSFileManager defaultManager] removeItemAtPath: applicationsApp error: nil];
    return [[NSFileManager defaultManager] moveItemAtPath: applicationsOld
                                                   toPath: applicationsApp
                                                    error: nil];
}

static BOOL restoreFromLAsTOld(NSString * applicationsApp, NSString * lAsTOld) {
    [[NSFileManager defaultManager] removeItemAtPath: applicationsApp error: nil];
    return [[NSFileManager defaultManager] moveItemAtPath: lAsTOld
                                                   toPath: applicationsApp
                                                    error: nil];
}

int main(int argc, char ** argv) {
    NSAutoreleasePool * pool = [[NSAutoreleasePool alloc] init];
    BOOL useOld = (argc > 1) && (strcmp(argv[1], "old") == 0);

    NSString * root = [NSTemporaryDirectory() stringByAppendingPathComponent: @"tbUpdateRestoreTest"];
    [[NSFileManager defaultManager] removeItemAtPath: root error: nil];
    NSString * applications = [root stringByAppendingPathComponent: @"Applications"];
    NSString * lAsT = [root stringByAppendingPathComponent: @"Library/Application Support/Tunnelblick"];
    NSString * applicationsApp = [applications stringByAppendingPathComponent: [APPLICATIONS_TB_APP lastPathComponent]];
    NSString * applicationsOld = [applications stringByAppendingPathComponent: @"Tunnelblick-old.app"];
    NSString * lAsTOld = [lAsT stringByAppendingPathComponent: [L_AS_T_TB_OLD lastPathComponent]];

    writeMarker(applicationsApp, @"new");
    writeMarker(lAsTOld, @"old");

    BOOL ok = useOld
        ? restoreWrongPath(applicationsApp, applicationsOld)
        : restoreFromLAsTOld(applicationsApp, lAsTOld);
    NSString * left = readMarker(applicationsApp);
    NSLog(@"mode=%s ok=%d dest=%@", useOld ? "old" : "new", ok, left);

    if (  useOld  ) {
        [[NSFileManager defaultManager] removeItemAtPath: root error: nil];
        [pool drain];
        if (  [left isEqualToString: @"old"]  ) {
            NSLog(@"FAIL: old path restored dest (expected dest gone)");
            return 1;
        }
        if (  left != nil  ) {
            NSLog(@"FAIL: dest still present: %@", left);
            return 1;
        }
        NSLog(@"RED: dest was removed; /Applications/Tunnelblick-old.app was missing");
        return 1;
    }

    if (  [L_AS_T_TB_OLD hasPrefix: @"/Applications/"]  ) {
        NSLog(@"FAIL: L_AS_T_TB_OLD is under /Applications (%@)", L_AS_T_TB_OLD);
        [[NSFileManager defaultManager] removeItemAtPath: root error: nil];
        [pool drain];
        return 1;
    }
    NSString * helperSrc = [NSString stringWithContentsOfFile: @"TunnelblickUpdateHelper.m"
                                                     encoding: NSUTF8StringEncoding
                                                        error: nil];
    if (  helperSrc == nil  ) {
        NSLog(@"FAIL: could not read TunnelblickUpdateHelper.m");
        [[NSFileManager defaultManager] removeItemAtPath: root error: nil];
        [pool drain];
        return 1;
    }
    if (  [helperSrc rangeOfString: @"tbForceMovePath: L_AS_T_TB_OLD toPath: APPLICATIONS_TB_APP"].location == NSNotFound  ) {
        NSLog(@"FAIL: production restore does not use L_AS_T_TB_OLD");
        [[NSFileManager defaultManager] removeItemAtPath: root error: nil];
        [pool drain];
        return 1;
    }
    if (  [helperSrc rangeOfString: @"/Applications/Tunnelblick-old.app"].location != NSNotFound  ) {
        NSLog(@"FAIL: production still names /Applications/Tunnelblick-old.app");
        [[NSFileManager defaultManager] removeItemAtPath: root error: nil];
        [pool drain];
        return 1;
    }

    if (  ! ok  ) {
        NSLog(@"FAIL: restore from L_AS_T/Tunnelblick-old.app returned NO");
        [[NSFileManager defaultManager] removeItemAtPath: root error: nil];
        [pool drain];
        return 1;
    }
    if (  ! [left isEqualToString: @"old"]  ) {
        NSLog(@"FAIL: dest was not restored from L_AS_T/Tunnelblick-old.app (got %@)", left);
        [[NSFileManager defaultManager] removeItemAtPath: root error: nil];
        [pool drain];
        return 1;
    }

    [[NSFileManager defaultManager] removeItemAtPath: root error: nil];
    [pool drain];
    NSLog(@"PASS");
    return 0;
}
