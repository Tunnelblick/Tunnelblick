#import <Foundation/Foundation.h>
#import <stdio.h>
#import <string.h>
#import <unistd.h>

static BOOL writeAtomically(NSString * path, NSString * contents) {
    return [contents writeToFile: path atomically: YES encoding: NSUTF8StringEncoding error: nil];
}

static NSString * readFile(NSString * path) {
    return [NSString stringWithContentsOfFile: path encoding: NSUTF8StringEncoding error: nil];
}

static BOOL replaceDeleteFirst(NSString * destPath, NSString * contents, BOOL writeSucceeds) {
    unlink([destPath fileSystemRepresentation]);
    if (  ! writeSucceeds  ) {
        return NO;
    }
    return writeAtomically(destPath, contents);
}

static BOOL replaceViaNew(NSString * destPath, NSString * contents, BOOL writeSucceeds) {
    NSString * tempPath = [destPath stringByAppendingString: @".new"];
    unlink([tempPath fileSystemRepresentation]);
    if (  ! writeSucceeds  ) {
        return NO;
    }
    if (  ! writeAtomically(tempPath, contents)  ) {
        return NO;
    }
    if (  0 != rename([tempPath fileSystemRepresentation], [destPath fileSystemRepresentation])  ) {
        unlink([tempPath fileSystemRepresentation]);
        return NO;
    }
    return YES;
}

int main(int argc, char ** argv) {
    NSAutoreleasePool * pool = [[NSAutoreleasePool alloc] init];
    BOOL useOld = (argc > 1) && (strcmp(argv[1], "old") == 0);

    NSString * dir = [NSTemporaryDirectory() stringByAppendingPathComponent: @"tbPlistReplaceTest"];
    [[NSFileManager defaultManager] removeItemAtPath: dir error: nil];
    [[NSFileManager defaultManager] createDirectoryAtPath: dir withIntermediateDirectories: YES attributes: nil error: nil];
    NSString * dest = [dir stringByAppendingPathComponent: @"daemon.plist"];
    writeAtomically(dest, @"old");

    BOOL ok = useOld
        ? replaceDeleteFirst(dest, @"new", NO)
        : replaceViaNew(dest, @"new", NO);
    NSString * left = readFile(dest);
    BOOL kept = [left isEqualToString: @"old"];
    NSLog(@"mode=%s write-fail ok=%d dest=%@", useOld ? "old" : "new", ok, left);

    if (  useOld  ) {
        [[NSFileManager defaultManager] removeItemAtPath: dir error: nil];
        [pool drain];
        if (  kept  ) {
            NSLog(@"FAIL: old path kept dest (expected dest gone)");
            return 1;
        }
        NSLog(@"RED: dest was removed when the write failed");
        return 1;
    }

    if (  ! kept  ) {
        NSLog(@"FAIL: dest was removed when the write to .new failed");
        [[NSFileManager defaultManager] removeItemAtPath: dir error: nil];
        [pool drain];
        return 1;
    }

    if (  ! replaceViaNew(dest, @"new", YES)  ) {
        NSLog(@"FAIL: successful replace returned NO");
        [[NSFileManager defaultManager] removeItemAtPath: dir error: nil];
        [pool drain];
        return 1;
    }
    if (  ! [readFile(dest) isEqualToString: @"new"]  ) {
        NSLog(@"FAIL: dest was not replaced");
        [[NSFileManager defaultManager] removeItemAtPath: dir error: nil];
        [pool drain];
        return 1;
    }

    [[NSFileManager defaultManager] removeItemAtPath: dir error: nil];
    [pool drain];
    NSLog(@"PASS");
    return 0;
}
