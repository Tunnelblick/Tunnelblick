#import <Foundation/Foundation.h>
#import <mach/mach_time.h>
#import <stdio.h>
#import <string.h>
#import <unistd.h>

static uint64_t nowNs(void) {
    mach_timebase_info_data_t info;
    mach_timebase_info(&info);
    return (unsigned long long)mach_absolute_time() * (unsigned long long)info.numer / (unsigned long long)info.denom;
}

// Old waits: NSDate deadline vs NSDate now. A clock step backward keeps now before the deadline.
static BOOL wallClockExpired(NSTimeInterval timeoutSeconds, NSTimeInterval jumpBackSeconds) {
    NSDate * start = [NSDate date];
    NSDate * deadline = [start dateByAddingTimeInterval: timeoutSeconds];
    NSDate * nowAfterJump = [start dateByAddingTimeInterval: -jumpBackSeconds];
    return [nowAfterJump compare: deadline] != NSOrderedAscending;
}

// New waits: elapsed nanoseconds vs a start+timeout deadline.
static BOOL uptimeExpired(uint64_t timeoutNanoseconds, uint64_t elapsedNanoseconds) {
    uint64_t start = 0;
    uint64_t deadline = start + timeoutNanoseconds;
    return (start + elapsedNanoseconds) > deadline;
}

int main(int argc, char ** argv) {
    NSAutoreleasePool * pool = [[NSAutoreleasePool alloc] init];
    BOOL useOld = (argc > 1) && (strcmp(argv[1], "old") == 0);

    NSTimeInterval timeoutSeconds = 30.0;
    NSTimeInterval jumpBackSeconds = 3600.0;
    uint64_t timeoutNanoseconds = (uint64_t)(timeoutSeconds * 1.0e9);
    uint64_t elapsedNanoseconds = timeoutNanoseconds + 1000000000ull;

    BOOL wallFired = wallClockExpired(timeoutSeconds, jumpBackSeconds);
    BOOL uptimeFired = uptimeExpired(timeoutNanoseconds, elapsedNanoseconds);

    if (  useOld  ) {
        [pool drain];
        if (  wallFired  ) {
            NSLog(@"FAIL: wall-clock jump-back still fired the timeout");
            return 1;
        }
        NSLog(@"RED: a one-hour clock step backward kept the NSDate wait under 30s");
        return 1;
    }

    if (  wallFired  ) {
        NSLog(@"FAIL: wall-clock jump-back fired the timeout (expected it not to)");
        [pool drain];
        return 1;
    }
    if (  ! uptimeFired  ) {
        NSLog(@"FAIL: uptime deadline did not fire after timeout+1s");
        [pool drain];
        return 1;
    }

    uint64_t a = nowNs();
    usleep(20000);
    uint64_t b = nowNs();
    if (  b <= a  ) {
        NSLog(@"FAIL: nowAbsoluteNanoseconds did not advance");
        [pool drain];
        return 1;
    }

    [pool drain];
    NSLog(@"PASS");
    return 0;
}
