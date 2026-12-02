/*
 * Copyright 2014, 2015, 2016, 2018, 2019, 2026 by Jonathan K. Bullard. All rights reserved.
 *
 *  This file is part of Tunnelblick.
 *
 *  Tunnelblick is free software: you can redistribute it and/or modify
 *  it under the terms of the GNU General Public License version 2
 *  as published by the Free Software Foundation.
 *
 *  Tunnelblick is distributed in the hope that it will be useful,
 *  but WITHOUT ANY WARRANTY; without even the implied warranty of
 *  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 *  GNU General Public License for more details.
 *
 *  You should have received a copy of the GNU General Public License
 *  along with this program (see the file COPYING included with this
 *  distribution); if not, see http://www.gnu.org/licenses/.


 NOTE: THIS PROGRAM MUST BE RUN AS ROOT. IT IS AN macOS LAUNCHDAEMON

 This daemon is used by the Tunnelblick GUI to start and stop OpenVPN instances and perform other activities that require root access.

 It is a modified version of SampleD.c, a sample program supplied by Apple.

 It is invoked with no arguments.

 When tunnelblickd detects that it is on the first run since boot:
 1. it checks for the presence of a file, /Library/Application Support/Tunnelblick/restore-secondary.txt.
 if present, tunnelblickd will enable each service listed in a separate line in the file and then delete the file.
 2. tunnelblickd checks for the presence of a file, /Library/Application Support/Tunnelblick/restore-ipv6.txt.
 if present, tunnelblickd will restore IPv6 to "Automatic" for each service listed in a separate line in the file and then delete the file.
 3. It deletes the contents of the folder at L_AS_T_EXPECT_DISCONNECT_FOLDER_PATH.
 4. It deletes /Library/Application Support/Tunnelblick/shutting-down-computer.txt.

 */

#import <asl.h>
#import <errno.h>
#import <time.h>
#import <fcntl.h>
#import <grp.h>   // initgroups, setgroups
#import <launch.h>
#import <pwd.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/event.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <sys/sysctl.h>
#import <sys/time.h>
#import <sys/types.h>

#import <unistd.h>

#import "defines.h"
#import "NSTask+TB.h"

// All the "asl" logging is deprecated; ignore that for now
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

#define BOOT_INFO_FILE_PATH   [L_AS_T stringByAppendingPathComponent: @"last-reboot-info.txt"]

// Maximum number of bytes of the command in a request to log
#define MAX_COMMAND_BYTES_TO_LOG 15

// Maximum number of bytes of a request to log
#define MAX_REQUEST_BYTES_TO_LOG (  strlen(TUNNELBLICKD_OPENVPNSTART_HEADER_C) + MAX_COMMAND_BYTES_TO_LOG  )


static gid_t      gRootGroups[NGROUPS_MAX]; // used to restore groups for root setting them for client
static int        gRootGroupCount = -1;     // -1 = not saved yet
static BOOL       gFatalIdentityError = NO; // set when we could not get back to root
static BOOL       gResponseStarted = NO;    // reset for each request
static NSString * gUserName = nil;          // short username of client
static NSString * gUserHome = nil;          // path of client's home directory

static BOOL saveRootGroups(aslclient asl, aslmsg log_msg) {

    // Must be called once at startup, while we are fully root.

    int n = getgroups(NGROUPS_MAX, gRootGroups);
    if (  n < 0  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "getgroups() failed: %m");
        return NO;
    }
    gRootGroupCount = n;
    return YES;
}

static BOOL restoreRootIdentity(aslclient asl, aslmsg log_msg) {

    // Order matters: euid must be 0 before egid and groups can be changed.
    BOOL ok = YES;

    if (  geteuid() != 0  &&  seteuid(0) != 0  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "seteuid(0) failed: %m");
        ok = NO;
    }
    if (  ok  &&  getegid() != 0  &&  setegid(0) != 0  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "setegid(0) failed: %m");
        ok = NO;
    }
    if (  ok  ) {
        if (  gRootGroupCount < 0  ) {
            asl_log(asl, log_msg, ASL_LEVEL_ERR, "Root's group list was never saved");
            ok = NO;
        } else if (  setgroups(gRootGroupCount, gRootGroups) != 0  ) {
            asl_log(asl, log_msg, ASL_LEVEL_ERR, "setgroups() failed restoring root's groups: %m");
            ok = NO;
        }
    }

    if (  ! ok  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ALERT, "Could not restore root identity; will exit after this request");
    }

    return ok;
}

static BOOL setFdCloexec(int fd, aslclient asl, aslmsg log_msg) {

    int flags = fcntl(fd, F_GETFD);

    if ( flags == -1 ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR,
                "fcntl(%d, F_GETFD) failed: %m", fd);
        return NO;
    }

    if ( fcntl(fd, F_SETFD, flags | FD_CLOEXEC) == -1 ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR,
                "fcntl(%d, F_SETFD, FD_CLOEXEC) failed: %m", fd);
        return NO;
    }

    return YES;
}

static BOOL tunnelblickNotInApplications(void) {

    // Returns TRUE if /Applications/Tunnelblick.app does not (or did not) exist for TBD_APPLICATIONS_MISSING_SECONDS.

    static BOOL tunnelblickWasNotInApplications = FALSE;

    if (  tunnelblickWasNotInApplications  ) {
        return TRUE;
    }

    // Make sure it doesn't exist for a while, in case it is being replaced
    uint i;
    for (  i=0; i<(TBD_APPLICATIONS_MISSING_SECONDS * 10); i++  ) {
        if (  [NSFileManager.defaultManager fileExistsAtPath: APPLICATIONS_TB_APP]  ) {
            return FALSE;
        }
        usleep(ONE_TENTH_OF_A_SECOND_IN_MICROSECONDS);
    }

    tunnelblickWasNotInApplications = TRUE;

    return TRUE;
}

static BOOL sanityChecks(aslclient  asl,
                         aslmsg     log_msg) {

    // Make sure we are root:wheel
    if (   (getuid()  != 0)
        || (getgid()  != 0)
        || (geteuid() != 0)
        || (getegid() != 0)
        ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Not root:wheel; our uid = %lu; our euid = %lu; our gid = %lu; our egid = %lu",
                (unsigned long)getuid(), (unsigned long)geteuid(), (unsigned long)getgid(), (unsigned long)getegid());
        return FALSE;
    }

#ifndef TBDebug
    // Make sure we are in L_AS_T
    NSString * ourPath = nil;
    NSString * bundlePath = NSBundle.mainBundle.bundlePath;
    if (  [bundlePath.lastPathComponent isEqualToString: @"Resources"]  ) {
        ourPath = [bundlePath stringByAppendingPathComponent: @"tunnelblickd"];
    } else if (  [bundlePath.pathExtension isEqualToString: @"app"]  ) {
        ourPath = [[[bundlePath
                     stringByAppendingPathComponent: @"Contents"]
                    stringByAppendingPathComponent: @"Resources"]
                   stringByAppendingPathComponent: @"tunnelblickd"];
    } else {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Not as expected: bundlePath = %s", bundlePath.UTF8String);
        return FALSE;
    }

    if (  ! [[L_AS_T_TB_APP stringByAppendingPathComponent: @"Contents/Resources/tunnelblickd"] isEqualToString: ourPath]  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "tunnelblickd is not located where expected: %s", ourPath.UTF8String);
        return FALSE;
    }

    if (  tunnelblickNotInApplications()  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Tunnelblick is not in /Applications. Removing tunnelblickd .plist");
        [NSFileManager.defaultManager removeItemAtPath: TUNNELBLICKD_PLIST_PATH error: nil];
        return FALSE;
    }

    NSString * tunnelblickdInApplicationsPath = [APPLICATIONS_TB_APP stringByAppendingPathComponent: @"Contents/Resources/tunnelblickd"];
    if (  ! [NSFileManager.defaultManager contentsEqualAtPath: ourPath andPath: tunnelblickdInApplicationsPath]  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "tunnelblickd copies are not identical");
        return FALSE;
    }
#endif

    return TRUE;
}

static void signal_handler(int signalNumber) {

    (void)signalNumber;    // SIGTERM is observed through kqueue (EVFILT_SIGNAL); the handler only prevents the default action
}

static NSDictionary * getSafeEnvironment(NSString * userName,
                                         NSString * userHome) {

    // Create our own environment to guard against Shell Shock (BashDoor) and similar vulnerabilities in bash
    // (Even if bash is not being launched directly, whatever is being launched could invoke bash;
    //  for example, tunnelblick-helper launches openvpn which can invoke bash for scripts)

    NSDictionary * env = [NSDictionary dictionaryWithObjectsAndKeys:
                          STANDARD_PATH,          @"PATH",
                          NSTemporaryDirectory(), @"TMPDIR",
                          userName,               @"USER",
                          userName,               @"LOGNAME",
                          userHome,               @"HOME",
                          TOOL_PATH_FOR_BASH,     @"SHELL",
                          @"unix2003",            @"COMMAND_MODE",
                          nil];

    return env;
}

static BOOL becomeTheClient(uid_t       client_euid,
                            gid_t       client_egid,
                            aslclient   asl,
                            aslmsg      log_msg) {

    // Pretend we are the client while running tunnelblick-helper:
    // replace supplementary groups, then egid, then euid.
    // On any failure, restore root's identity and return FALSE.

    if (   (getuid()  != 0)
        || (geteuid() != 0)
        || (getegid() != 0)  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR,
                "becomeTheClient: must start as root; uid = %lu; euid = %lu; egid = %lu",
                (unsigned long)getuid(), (unsigned long)geteuid(), (unsigned long)getegid());
        return FALSE;
    }

    if (  initgroups(gUserName.UTF8String, (int)client_egid) != 0  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR,
                "becomeTheClient: initgroups('%s', %lu) failed: %m",
                gUserName.UTF8String, (unsigned long)client_egid);
        if (  ! restoreRootIdentity(asl, log_msg)  ) {
            gFatalIdentityError = YES;
        }
        return FALSE;
    }

    if (  setegid(client_egid) != 0  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR,
                "becomeTheClient: setegid(%lu) failed: %m", (unsigned long)client_egid);
        if (  ! restoreRootIdentity(asl, log_msg)  ) {
            gFatalIdentityError = YES;
        }
        return FALSE;
    }

    if (  seteuid(client_euid) != 0  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR,
                "becomeTheClient: seteuid(%lu) failed: %m", (unsigned long)client_euid);
        if (  ! restoreRootIdentity(asl, log_msg)  ) {
            gFatalIdentityError = YES;
        }
        return FALSE;
    }

    if (   (geteuid() != client_euid)
        || (getegid() != client_egid)  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR,
                "becomeTheClient: identity check failed; euid = %lu; egid = %lu",
                (unsigned long)geteuid(), (unsigned long)getegid());
        if (  ! restoreRootIdentity(asl, log_msg)  ) {
            gFatalIdentityError = YES;
        }
        return FALSE;
    }

    return TRUE;
}

static NSString * TBMessageForLog(int         status,
                                  NSString ** stdOutStringPtr,
                                  NSString ** stdErrStringPtr) {

    // Constructs a message for the log with any contents of stdOutStringPtr if status is nonzero,
    // and any contents of stdErrStringPtr.
    //
    // Clamps size of the message at TBD_LOG_ENTRY_MAX_CHARACTERS, but oesn't escape non-printables
    // from the two strings; we want to be able to read the log entry.
    //
    // Returns nil if the message would be of zero length.

    NSString * message = nil;

    if (   (status != EXIT_SUCCESS)
        && (stdOutStringPtr != NULL)
        && ((*stdOutStringPtr).length != 0)  )  {
        message = [NSString stringWithFormat: @"stdout = '%@'\n", *stdOutStringPtr];
    }

    if (   (stdErrStringPtr != NULL)
        && ((*stdErrStringPtr).length != 0)  ) {
        message = [NSString stringWithFormat: @"%@stderr = '%@'", (message ? message : @""), *stdErrStringPtr];
    }

    if (  message.length > TBD_LOG_ENTRY_MAX_CHARACTERS  ) {
        message = [message substringToIndex: TBD_LOG_ENTRY_MAX_CHARACTERS];
    }

    if (  message.length != 0  ) {
        return message;
    }

    return nil;
}

static void appendToString(NSString ** ptr, NSString * message) {

    if (  ptr != NULL  ) {
        *ptr = [(*ptr ? *ptr : @"") stringByAppendingString: message];
    }
}

static NSString * escapeNonPrintables(const char * input, size_t max_length) {

    // Returns an autoreleased NSString containing an escaped representation
    // of the first max_length bytes of the input string, or @"(NULL)" if input is NULL.
    //
    // Uses C-style escapes (\a \b \t \n \v \f \r \\) where they exist.
    // Other bytes outside 0x20-0x7E become \ooo (three octal digits).

    if (  input == NULL  ) {
        return @"(NULL)";
    }

    size_t len = strnlen(input, max_length);
    if (  len > max_length  ) {
        len = max_length;
    }

    NSMutableString * out = [NSMutableString stringWithCapacity:len];

    for (  size_t i = 0; i < len; i++  ) {
        unsigned char c = (unsigned char)input[i];
        switch (c) {
            case '\a': [out appendString: @"\\a"];  break;
            case '\b': [out appendString: @"\\b"];  break;
            case '\t': [out appendString: @"\\t"];  break;
            case '\n': [out appendString: @"\\n"];  break;
            case '\v': [out appendString: @"\\v"];  break;
            case '\f': [out appendString: @"\\f"];  break;
            case '\r': [out appendString: @"\\r"];  break;
            case '\\': [out appendString: @"\\\\"]; break;
            default:
                if (c >= 0x20 && c <= 0x7E) {
                    [out appendFormat: @"%c", c];
                } else {
                    [out appendFormat: @"\\%03o", c];
                }
                break;
        }
    }
    return out;
}


static OSStatus runTool(uid_t        client_euid,
                        gid_t        client_egid,
                        NSString *   userName,
                        NSString *   userHome,
                        NSString *   launchPath,
                        NSArray  *   arguments,
                        NSString * * stdOutStringPtr,
                        NSString * * stdErrStringPtr,
                        aslclient    asl,
                        aslmsg       log_msg) {

    // Runs a command or script, returning its exit status, stdout, and stderr.
    // On a failure of tunnelblickd itself (not of the tool), returns
    // OPENVPNSTART_TUNNELBLICKD_ERROR and appends a message to *stdErrStringPtr.

    if (   (launchPath.length == 0)
        || (userName == nil)
        || (userHome == nil)  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "runTool: invalid argument(s)");
        appendToString(stdErrStringPtr, @"tunnelblickd: invalid internal arguments\n");
        return OPENVPNSTART_TUNNELBLICKD_ERROR;
    }

    NSTask * task = [[[NSTask alloc] init] autorelease];

    [task setLaunchPath:           launchPath];
    [task setArguments:            arguments];
    [task setCurrentDirectoryPath: @"/private/tmp"];
    [task setEnvironment:          getSafeEnvironment(userName, userHome)];

    BOOL becameTheClient = NO;

    if (   (client_euid != 0)
        || (client_egid != 0)  ) {
        if (  ! becomeTheClient(client_euid, client_egid, asl, log_msg)  ) {
            asl_log(asl, log_msg, ASL_LEVEL_ERR,
                    "Could not become client %lu:%lu; uid = %lu; euid = %lu; gid = %lu; egid = %lu",
                    (unsigned long)client_euid, (unsigned long)client_egid,
                    (unsigned long)getuid(), (unsigned long)geteuid(),
                    (unsigned long)getgid(), (unsigned long)getegid());
            appendToString(stdErrStringPtr, @"tunnelblickd: could not switch to the requesting user\n");
            return OPENVPNSTART_TUNNELBLICKD_ERROR;
        }
        becameTheClient = YES;
    }

    NSError * error = nil;
    NSString * exceptionReason = nil;
    BOOL launched = NO;

    // Timeouts are purposefully generous. The termination timeout is less than the
    // kill timeout to give the tool time to exit gracefully before being killed.
    @try {
        launched = [task tbLaunchAndWaitUntilDoneWithTerminationTimeout: TBD_HELPER_TERMINATE_SECONDS
                                                            killTimeout: TBD_HELPER_KILL_SECONDS
                                                           drainTimeout: TBD_TASK_PIPE_DRAIN_SECONDS
                                                        pollingInterval: TBD_HELPER_POLL_SECONDS
                                                                 stdOut: stdOutStringPtr
                                                                 stdErr: stdErrStringPtr
                                                                  error: &error];
    } @catch (NSException * e) {
        exceptionReason = [[[e reason] copy] autorelease];
    }

    // Always go back to root, whatever happened above
    if (  becameTheClient  ) {
        if (  ! restoreRootIdentity(asl, log_msg)  ) {
            gFatalIdentityError = YES;
            asl_log(asl, log_msg, ASL_LEVEL_ALERT, "Could not restore root identity; will exit after this request");
            appendToString(stdErrStringPtr, @"tunnelblickd: internal error; the daemon will restart\n");
        }
    }
    OSStatus status = OPENVPNSTART_TUNNELBLICKD_ERROR;

    if (  ! launched  ) {
        NSString * why = (  exceptionReason
                          ? exceptionReason
                          : (  error.localizedDescription
                             ? error.localizedDescription
                             : @"unknown error"));

        NSString * outcome = nil;
        if (   (exceptionReason == nil)
            && [error.domain isEqualToString: TBTaskLaunchAndWaitErrorDomain]  ) {
            switch (  error.code  ) {
                case TBTaskLaunchAndWaitErrorSentSIGKILL:
                    outcome = [NSString stringWithFormat:
                               @"did not exit within %d seconds and was killed",
                               TBD_HELPER_KILL_SECONDS];
                    break;
                case TBTaskLaunchAndWaitErrorExitedAfterTerminationRequest:
                    outcome = [NSString stringWithFormat:
                               @"did not exit within %d seconds and was terminated",
                               TBD_HELPER_TERMINATE_SECONDS];
                    break;
                case TBTaskLaunchAndWaitErrorKillFailedButTaskIsRunning:
                case TBTaskLaunchAndWaitErrorInvalidProcessIdentifierCannotBeKilled:
                    outcome = @"did not exit in time and could not be killed; it may still be running";
                    break;
                case TBTaskLaunchAndWaitErrorExternalSignal:
                    outcome = @"was terminated by a signal";
                    break;
                default:
                    break;
            }
        }

        if (  outcome  ) {
            asl_log(asl, log_msg, ASL_LEVEL_WARNING, "'%s' %s",
                    launchPath.lastPathComponent.UTF8String, outcome.UTF8String);
            appendToString(stdErrStringPtr,
                           [NSString stringWithFormat: @"tunnelblickd: '%@' %@\n",
                            launchPath.lastPathComponent, outcome]);
        } else {
            asl_log(asl, log_msg, ASL_LEVEL_NOTICE, "Failed to run '%s': %s",
                    launchPath.UTF8String, why.UTF8String);
            appendToString(stdErrStringPtr,
                           [NSString stringWithFormat: @"tunnelblickd: could not run '%@': %@\n",
                            launchPath.lastPathComponent, why]);
        }
    } else {
        status = [task terminationStatus];
    }

    NSString * message = TBMessageForLog(status, stdOutStringPtr, stdErrStringPtr);

    if (  message  ) {
        asl_log(asl, log_msg, ASL_LEVEL_WARNING, "'%s' returned status = %ld\n%s",
                launchPath.lastPathComponent.UTF8String, (long)status, message.UTF8String);
    }

    return status;
}

static NSTimeInterval systemBootSecondsSinceEpoch(NSError ** error) {

    struct timeval bootTime = {0};
    size_t size = sizeof(bootTime);

    if (  sysctlbyname("kern.boottime", &bootTime, &size, NULL, 0) != 0  ) {
        if (  error != NULL  ) {
            int the_errno = errno;
            *error = [NSError errorWithDomain: NSPOSIXErrorDomain
                                         code: the_errno
                                     userInfo: @{
                NSLocalizedDescriptionKey :
                    [NSString stringWithFormat:@"Could not read kern.boottime: %s",
                     strerror(the_errno)]
            }];
        }
        return 0.0;
    }

    if (  size != sizeof(bootTime)  ) {
        if (  error != NULL  ) {
            *error = [NSError errorWithDomain:@"BootTimeError"
                                         code:1
                                     userInfo: @{
                NSLocalizedDescriptionKey :
                    @"kern.boottime returned an unexpected data size."
            }];
        }
        return 0.0;
    }

    NSTimeInterval secondsSinceEpoch = ((NSTimeInterval)bootTime.tv_sec +
                                        (NSTimeInterval)bootTime.tv_usec / 1000000.0);

    return secondsSinceEpoch;
}

static BOOL createFileAtPath(NSString * path,
                             NSData   * contents,
                             aslclient  asl,
                             aslmsg     log_msg) {

    // Create a file readable only by root with the specified contents. The file's parent folder must exist.

    NSDictionary * attributes = @{NSFileOwnerAccountID      : @0,
                                  NSFileGroupOwnerAccountID : @0,
                                  NSFilePosixPermissions    : @0600};

    if (  ! [ NSFileManager.defaultManager createFileAtPath: path
                                                   contents: contents
                                                 attributes: attributes]  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Error creating file at '%s'", path.UTF8String);
        return NO;
    }

    return YES;
}

static void updateLastBootInfo(NSTimeInterval   mostRecentBoot,
                               aslclient        asl,
                               aslmsg           log_msg) {

    NSError * error;
    if (  ! [NSFileManager.defaultManager removeItemAtPath: BOOT_INFO_FILE_PATH error: &error]  ) {
        if ( ! (   [error.domain isEqualToString:NSCocoaErrorDomain]
                && (error.code == NSFileNoSuchFileError) )  ) {
            asl_log(asl, log_msg, ASL_LEVEL_ERR, "Error trying to delete '%s': %s",
                    [BOOT_INFO_FILE_PATH UTF8String], [[error description] UTF8String]);
        }
    }

    const char * mostRecentBootStringC = [[NSString stringWithFormat: @"%f", mostRecentBoot] UTF8String];

    if (  ! createFileAtPath(BOOT_INFO_FILE_PATH,
                             [NSData dataWithBytes: mostRecentBootStringC
                                            length: strlen(mostRecentBootStringC)],
                             asl,
                             log_msg)  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Could not create %s", [BOOT_INFO_FILE_PATH UTF8String]);
    } else {
        asl_log(asl, log_msg, ASL_LEVEL_DEBUG, "Wrote %s", [BOOT_INFO_FILE_PATH UTF8String]);
    }
}


static BOOL isFirstRunAfterBootUsingBootTime(aslclient asl,
                                             aslmsg    log_msg) {

    // Consider this to be the first run after boot if
    //
    //    (A) L_AS_T/last-reboot-info.txt does not exist;
    //     or
    //    (B) The time-since-1970 in that file is equal to or more than 5 seconds from the time-since-1970 of the most recent boot.

    BOOL firstRunAfterBoot = FALSE;
    NSError * error = nil;

    NSTimeInterval mostRecentBoot = systemBootSecondsSinceEpoch(&error);
    if (  mostRecentBoot == 0.0  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ALERT, ("Could not obtain system boot time. Error was %s\n"
                                                "Considering this to not be the first run after boot"),
                error.description.UTF8String);
        return FALSE;
    }

    NSString * infoFileContents = [NSString stringWithContentsOfFile: BOOT_INFO_FILE_PATH
                                                            encoding: NSUTF8StringEncoding
                                                               error: &error];
    if (  infoFileContents  ) {

        NSTimeInterval lastKnownBoot = (NSTimeInterval)[infoFileContents doubleValue];

        // Consider it the same boot if the times are less than five seconds apart. That is similar to the
        // old way of determining if this is the first run after a boot, and will work if the computer
        // has not been sleeping. If it has been sleeping more than a few seconds, the old way would
        // have reported, incorrectly, that it was the first run after a boot. This should handle the
        // transition from the old way of determining a first run after boot to the new way.

        if (  fabs(lastKnownBoot - mostRecentBoot) < 5.0  ) {
            asl_log(asl, log_msg, ASL_LEVEL_INFO,
                    "This boot time is about the same as the last known boot time; this is not first run after boot");
        } else {
            asl_log(asl, log_msg, ASL_LEVEL_INFO,
                    "This boot time (%f) is different from the last boot time (%f); this is the first run after boot",
                    mostRecentBoot, lastKnownBoot);
            firstRunAfterBoot = TRUE;
        }
    } else {
        if (   [error.domain isEqualToString:NSCocoaErrorDomain]
            && (   (error.code == NSFileReadNoSuchFileError)
                || (error.code == NSFileNoSuchFileError) )  ) {
            asl_log(asl, log_msg, ASL_LEVEL_INFO,
                    "%s doesn't exist; this is the first run after boot",
                    BOOT_INFO_FILE_PATH.description.UTF8String);
            firstRunAfterBoot = TRUE;
        } else {
            asl_log(asl, log_msg, ASL_LEVEL_ALERT,
                    ("Error reading '%s': %s\n"
                     "Considering this to not be the first run after boot"),
                    BOOT_INFO_FILE_PATH.description.UTF8String, error.description.UTF8String);
        }
    }

    if (  firstRunAfterBoot  ) {
        updateLastBootInfo(mostRecentBoot, asl, log_msg);
    }

    return firstRunAfterBoot;
}

static NSString * currentBootSessionUUID(NSError ** error) {

    char buffer[64];
    size_t size = sizeof(buffer);

    if (  sysctlbyname("kern.bootsessionuuid", buffer, &size, NULL, 0) != 0  ) {
        int savedErrno = errno;
        if (  error != NULL  ) {
            *error = [NSError errorWithDomain: NSPOSIXErrorDomain
                                         code: savedErrno
                                     userInfo: @{NSLocalizedDescriptionKey:
                                                     [NSString stringWithFormat: @"Could not read kern.bootsessionuuid: %s",
                                                      strerror(savedErrno)]}];
        }
        return nil;
    }

    buffer[sizeof(buffer) - 1] = '\0';
    NSString * uuid = [NSString stringWithUTF8String: buffer];
    NSUUID * check = (  uuid ? [[[NSUUID alloc] initWithUUIDString: uuid] autorelease] : nil  );
    if (  check == nil  ) {
        if (  error != NULL  ) {
            *error = [NSError errorWithDomain: @"BootSessionError" code: 1
                                     userInfo: @{NSLocalizedDescriptionKey: @"kern.bootsessionuuid is not a valid UUID"}];
        }
        return nil;
    }

    return uuid;
}

static BOOL isFirstRunAfterBoot(aslclient asl, aslmsg log_msg) {

    // Consider this to be the first run after boot if
    //
    //    (A) L_AS_T/last-reboot-info.txt does not exist; or
    //    (B) it contains a boot-session UUID different from the current one; or
    //    (C) it contains something that is not a UUID (written by an older version
    //        that stored a boot time), and that boot time is 5 or more seconds
    //        different from the current boot time.
    //
    // If the boot-session UUID cannot be read, falls back to the boot-time method.

    NSError * error = nil;

    NSString * current = currentBootSessionUUID(&error);
    if (  current == nil  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "%s; using the boot time instead",
                error.localizedDescription.UTF8String);
        return isFirstRunAfterBootUsingBootTime(asl, log_msg);
    }

    NSString * stored = [NSString stringWithContentsOfFile: BOOT_INFO_FILE_PATH
                                                  encoding: NSUTF8StringEncoding
                                                     error: &error];
    stored = [stored stringByTrimmingCharactersInSet: NSCharacterSet.whitespaceAndNewlineCharacterSet];

    BOOL firstRun;

    if (  stored == nil  ) {
        if (   [error.domain isEqualToString: NSCocoaErrorDomain]
            && (   (error.code == NSFileReadNoSuchFileError)
                || (error.code == NSFileNoSuchFileError)  )  ) {
            asl_log(asl, log_msg, ASL_LEVEL_INFO, "%s doesn't exist; this is the first run after boot",
                    BOOT_INFO_FILE_PATH.UTF8String);
            firstRun = YES;
        } else {
            asl_log(asl, log_msg, ASL_LEVEL_ALERT,
                    "Error reading '%s': %s\nConsidering this to not be the first run after boot",
                    BOOT_INFO_FILE_PATH.UTF8String, error.description.UTF8String);
            return NO;
        }
    } else if (  [[[NSUUID alloc] initWithUUIDString: stored] autorelease] != nil  ) {
        firstRun = ! ([stored caseInsensitiveCompare: current] == NSOrderedSame);
    } else {
        // Old format: a boot time. Use it once, then switch the file to the UUID.
        NSTimeInterval bootNow = systemBootSecondsSinceEpoch(&error);
        firstRun = (   (bootNow == 0.0)
                    || (fabs([stored doubleValue] - bootNow) >= 5.0)  );
    }

    if (  ! firstRun  ) {
        return NO;
    }

    if (  ! [current writeToFile: BOOT_INFO_FILE_PATH
                      atomically: YES
                        encoding: NSUTF8StringEncoding
                           error: &error]  ) {
        // Without a record, every launch would look like a first run and repeat the restore work
        asl_log(asl, log_msg, ASL_LEVEL_ALERT, "Could not write '%s': %s\nConsidering this to not be the first run after boot",
                BOOT_INFO_FILE_PATH.UTF8String, error.description.UTF8String);
        return NO;
    }

    return YES;
}

static BOOL restoreServicesFromFile(NSString *    path,
                                    NSArray  *    argumentsTemplate,   // arguments to networkservices, "%@" will be replaced with a service name
                                    NSString *    enabledDescription,
                                    NSString *    failedDescription,
                                    aslclient     asl,
                                    aslmsg        log_msg) {

    NSError * error = nil;
    NSString * servicesString = [NSString stringWithContentsOfFile: path
                                                          encoding: NSUTF8StringEncoding
                                                             error: &error];

    if (  servicesString == nil  ) {
        if (   [error.domain isEqualToString: NSCocoaErrorDomain]
            && (   (error.code == NSFileReadNoSuchFileError)
                || (error.code == NSFileNoSuchFileError)  )  ) {
            asl_log(asl, log_msg, ASL_LEVEL_DEBUG, "%s does not exist", path.UTF8String);
            return YES;
        }
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Could not read %s; error was %s",
                path.UTF8String, error.description.UTF8String);
        return NO;
    }

    BOOL allSucceeded = YES;
    BOOL processedService = NO;

    for (  NSString * service in [servicesString componentsSeparatedByString: @"\n"]  ) {
        if (  service.length == 0  ) {
            continue;
        }
        processedService = YES;

        NSMutableArray * arguments = [NSMutableArray arrayWithCapacity: argumentsTemplate.count];
        for (  NSString * component in argumentsTemplate  ) {
            [arguments addObject: (  [component isEqualToString: @"%@"] ? service : component  )];
        }

        OSStatus status = runTool(0, 0, @"root", @"/var/root", TOOL_PATH_FOR_NETWORKSETUP,
                                  arguments, nil, nil, asl, log_msg);
        if (  status == 0  ) {
            asl_log(asl, log_msg, ASL_LEVEL_INFO, enabledDescription.UTF8String, service.UTF8String);
        } else {
            allSucceeded = NO;
            asl_log(asl, log_msg, ASL_LEVEL_ERR, failedDescription.UTF8String, status, service.UTF8String);
        }
    }

    if (  ! processedService  ) {
        asl_log(asl, log_msg, ASL_LEVEL_WARNING,
                "%s exists but does not include any service names. Contents = '%s'",
                path.UTF8String, servicesString.UTF8String);
    }

    // Delete the file only after processing, and only if there were no failures.
    // Keeping it on failure lets the restore be retried on the next launch.
    if (  allSucceeded  ) {
        if (  [NSFileManager.defaultManager removeItemAtPath: path error: &error]  ) {
            asl_log(asl, log_msg, ASL_LEVEL_INFO, "Deleted %s", path.UTF8String);
        } else if (  ! (   [error.domain isEqualToString: NSCocoaErrorDomain]
                        && (error.code == NSFileNoSuchFileError)  )  ) {
            asl_log(asl, log_msg, ASL_LEVEL_ERR, "Could not delete %s; error was %s",
                    path.UTF8String, error.description.UTF8String);
        }
    } else {
        asl_log(asl, log_msg, ASL_LEVEL_WARNING, "%s will be retried at the next boot because not all services were restored",
                path.UTF8String);
    }

    return allSucceeded;
}

static void restoreSecondary(aslclient asl, aslmsg log_msg) {

    restoreServicesFromFile(@"/Library/Application Support/Tunnelblick/restore-secondary.txt",
                            @[ @"-setnetworkserviceenabled", @"%@", @"on" ],
                            @"Re-enabled %s",
                            @"Failed with status %d while trying to re-enable %s",
                            asl, log_msg);
}

static void restoreIpv6(aslclient asl, aslmsg log_msg) {

    restoreServicesFromFile(@"/Library/Application Support/Tunnelblick/restore-ipv6.txt",
                            @[ @"-setv6automatic", @"%@" ],
                            @"Restored IPv6 to 'Automatic' for %s",
                            @"Failed with status %d while trying to restore IPv6 to 'Automatic' for %s",
                            asl, log_msg);
}

static void clearExpectedDisconnectFolder(aslclient  asl,
                                          aslmsg     log_msg) {

    //
    // Get a list of paths of files to delete (so don't delete while enumerating)
    //
    NSString * fullPath;
    NSString * file;
    NSDirectoryEnumerator * dirEnum = [NSFileManager.defaultManager enumeratorAtPath: L_AS_T_EXPECT_DISCONNECT_FOLDER_PATH];
    NSMutableArray * arr = [NSMutableArray array];
    while (  (file = [dirEnum nextObject])  ) {
        [dirEnum skipDescendants];
        fullPath = [L_AS_T_EXPECT_DISCONNECT_FOLDER_PATH stringByAppendingPathComponent: file];
        [arr addObject: fullPath];
    }

    //
    // Delete the files
    //
    NSEnumerator * e = [arr objectEnumerator];
    while (  (fullPath = [e nextObject])  ) {
        NSError * error;
        if (  ! [NSFileManager.defaultManager removeItemAtPath: fullPath error: &error]  ) {
            asl_log(asl, log_msg, ASL_LEVEL_ERR, "Error while trying to delete %s: %s", [fullPath UTF8String], [[error description] UTF8String]);
        }
    }

    if (  arr.count == 0  ) {
        asl_log(asl, log_msg, ASL_LEVEL_INFO, "Nothing to clear in %s", [L_AS_T_EXPECT_DISCONNECT_FOLDER_PATH UTF8String]);
    } else {
        asl_log(asl, log_msg, ASL_LEVEL_INFO, "Cleared contents of %s", [L_AS_T_EXPECT_DISCONNECT_FOLDER_PATH UTF8String]);
    }
}

static BOOL errorIsFileNotFound(NSError * error) {

    if (  error == nil  ) {
        return NO;
    }

    if (   [error.domain isEqualToString: NSCocoaErrorDomain]
        && (   (error.code == NSFileNoSuchFileError)
            || (error.code == NSFileReadNoSuchFileError)  )  ) {
        return YES;
    }

    NSError * underlying = error.userInfo[NSUnderlyingErrorKey];
    return (   [underlying.domain isEqualToString: NSPOSIXErrorDomain]
            && (underlying.code == ENOENT)  );
}

static void removeShutdownFlagFile(aslclient  asl,
                                   aslmsg     log_msg) {

    NSString * path = @"/Library/Application Support/Tunnelblick/shutting-down-computer.txt";

    NSError * error = nil;

    if (  [NSFileManager.defaultManager removeItemAtPath: path error: &error]  ) {
        asl_log(asl, log_msg, ASL_LEVEL_INFO, "Deleted %s", path.UTF8String);
    } else if (  ! errorIsFileNotFound(error)  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Error removing %s: %s",
                path.UTF8String, error.description.UTF8String);
    }
}

static BOOL writeAll(int fd, const void * bytes, size_t length) {

    // Writes all of the bytes, retrying after EINTR and after partial writes.
    // Returns NO on any other error, including a send timeout (EAGAIN).

    const char * p = (const char *)bytes;

    while (  length > 0  ) {
        ssize_t n = write(fd, p, length);
        if (  n < 0  ) {
            if (  errno == EINTR  ) {
                continue;
            }
            return NO;
        }
        if (  n == 0  ) {
            errno = EIO;     // should not happen on a socket; avoid spinning
            return NO;
        }
        p      += n;
        length -= (size_t)n;
    }

    return YES;
}

//**************************************************************************************************************************
static BOOL configNameIsAcceptable(NSString *  cfgName,
                                   NSString ** reasonPtr) {

    // Returns NO and sets *reasonPtr (with a trailing LF) if the name is not acceptable.
    //
    // Mirrors tunnelblick-helper's configNameIsAcceptable() so that nothing is written to disk for a
    // name the helper would reject afterwards. KEEP IN SYNC WITH validateConfigName().

    NSString * reason = nil;

    if (  cfgName.length == 0  ) {
        reason = @"Configuration name is empty\n";
    } else if (  cfgName.length > MAX_LENGTH_OF_DISPLAY_NAME  ) {
        reason = @"Configuration name is too long\n";
    } else {
        for (  NSUInteger i = 0; i < cfgName.length; i++  ) {
            unichar c = [cfgName characterAtIndex: i];
            if (   (c < 0x0020)
                || (c == 0x007F)
                || (c > 0x00FF)  ) {
                reason = @"Configuration name contains a prohibited character\n";
                break;
            }
        }
    }

    if (  ! reason  ) {
        const char * nameC = cfgName.UTF8String;
        if (   (nameC == NULL)
            || [cfgName hasPrefix: @"."]
            || ([cfgName rangeOfString: @".."].length != 0)
            || (NULL != strpbrk(nameC, PROHIBITED_DISPLAY_NAME_CHARACTERS_CSTRING))  ) {
            reason = @"Configuration name contains a prohibited character or sequence\n";
        }
    }

    if (  reason  ) {
        if (  reasonPtr  ) {
            *reasonPtr = reason;
        }
        return NO;
    }

    return YES;
}

static BOOL configNameIsAcceptableForMip(NSString *  name,
                                         NSString ** stdoutStringPtr,
                                         aslclient   asl,
                                         aslmsg      log_msg) {

    // Returns NO after logging an error message if the name is not acceptable.

    NSString * reason = nil;
    if (  ! configNameIsAcceptable(name, &reason)  ) {
        if (  reason  ) {
            asl_log(asl, log_msg, ASL_LEVEL_ERR, "%s", reason.UTF8String);
            *stdoutStringPtr = [*stdoutStringPtr stringByAppendingString: reason];
        }
        return NO;
    }

    return YES;
}

static BOOL configurationExists(NSString * name,
                                unsigned   cfgLocCode,
                                NSString ** stdoutStringPtr,
                                aslclient   asl,
                                aslmsg      log_msg) {

    NSString * prefix = nil;

    switch (  cfgLocCode  ) {

        case CFG_LOC_PRIVATE:
        case CFG_LOC_ALTERNATE:
            prefix = [L_AS_T_USERS stringByAppendingPathComponent: gUserName];
            break;

        case CFG_LOC_DEPLOY:
            prefix = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent: @"Deploy"];
            break;

        case CFG_LOC_SHARED:
            prefix = [L_AS_T_SHARED stringByAppendingPathComponent: L_AS_T_USERS];
            break;

        default:
            break;
    }

    if (  ! prefix  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Configuration does not exist: Invalid cfgLocCode");
        *stdoutStringPtr = [*stdoutStringPtr stringByAppendingString: @"Configuration does not exist: Invalid cfgLocCode\n"];
        return NO;
    }

    NSString * path = [prefix stringByAppendingPathComponent: name];

    BOOL isDir = NO;
    if (   [NSFileManager.defaultManager fileExistsAtPath: path
                                              isDirectory: &isDir]
        && isDir  ) {
        return YES;
    }

    asl_log(asl, log_msg, ASL_LEVEL_ERR, "Configuration does not exist at path '%s'", path.UTF8String);
    *stdoutStringPtr = [*stdoutStringPtr stringByAppendingFormat: @"Configuration does not exist at path '%s'\n", path.UTF8String];
    return NO;
}

static BOOL storeMip(NSString *  cfgName,
                     unsigned    cfgLocCode,
                     NSString *  password,
                     NSString ** stdoutStringPtr,
                     aslclient   asl,
                     aslmsg      log_msg) {

    // Appends to *stdoutStringPtr with error messages, if any
    //
    // Validates cfgName BEFORE touching the file system: nothing is created or replaced
    // unless a configuration with that name exists.

    if (  ! configNameIsAcceptableForMip(cfgName, stdoutStringPtr, asl, log_msg)  ) {
        return NO;
    }

    if (  ! configurationExists(cfgName, cfgLocCode, stdoutStringPtr, asl, log_msg)  ) {
        return NO;
    }

    //
    // Encode the cfgName (which may have path separators in it) to a file name, by changing "/" to "-S"
    //
    // (Note there is a small chance of a collision: "abc/def" would encode the same as "abc-Sdef".
    //  For backward compatibility with existing "connect on system start" configurations,
    //  we don't encode "-" and "--" first.)
    //

    //
    // Get the .mip path and the password as C strings
    //

    NSString * name = [[cfgName
                        stringByAppendingPathExtension: @"mip"]
                       stringByReplacingOccurrencesOfString: @"/" withString: @"-S"];
    NSString * path = [L_AS_T_MIPS stringByAppendingPathComponent: name];
    const char * pathC = [path fileSystemRepresentation];

    const char * passwordC = [password cStringUsingEncoding: NSASCIIStringEncoding];
    if (  passwordC == NULL  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Management password must be ASCII");
        *stdoutStringPtr = [*stdoutStringPtr stringByAppendingString: @"Password is not ASCII\n"];
        return NO;
    }

    if (  strlen(passwordC) != LENGTH_OF_MANAGEMENT_PASSWORD  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Management password must be %d bytes long", LENGTH_OF_MANAGEMENT_PASSWORD);
        *stdoutStringPtr = [*stdoutStringPtr stringByAppendingFormat: @"Management password must be %d bytes long\n", LENGTH_OF_MANAGEMENT_PASSWORD];
        return NO;
    }

    //
    // Write to a temporary file in the same directory, then rename() it over the .mip.
    //

    // mkstemp() creates the file with O_EXCL and mode 0600, so there is no window with loose permissions,
    // and no umask change is needed.
    NSString * tmpTemplate = [L_AS_T_MIPS stringByAppendingPathComponent: @".mip-tmp-XXXXXX"];
    char tmpPathC[PATH_MAX];
    if (  strlcpy(tmpPathC, [tmpTemplate fileSystemRepresentation], sizeof(tmpPathC)) >= sizeof(tmpPathC)  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Temporary path too long");
        *stdoutStringPtr = [*stdoutStringPtr stringByAppendingString: @"Unable to create temporary file\n"];
        return NO;
    }

    int fd = mkstemp(tmpPathC);
    if (  fd == -1  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Unable to create a temporary file for '%s': %m", pathC);
        *stdoutStringPtr = [*stdoutStringPtr stringByAppendingFormat: @"Unable to create a temporary file for '%s'\n", pathC];
        return NO;
    }

    size_t len = strlen(passwordC);

    if (  ! writeAll(fd, passwordC, len)  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Unable to write to '%s': %m", tmpPathC);
        *stdoutStringPtr = [*stdoutStringPtr stringByAppendingFormat: @"Unable to write to '%s'\n", pathC];
        close(fd);
        unlink(tmpPathC);
        return NO;
    }

    if (  fchmod(fd, PERMS_SECURED_ROOT_RO) != 0  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Unable to chmod '%s' to %o: %m", tmpPathC, PERMS_SECURED_ROOT_RO);
        *stdoutStringPtr = [*stdoutStringPtr stringByAppendingFormat: @"Unable to chmod '%s' to 0%3o\n", pathC, PERMS_SECURED_ROOT_RO];
        close(fd);
        unlink(tmpPathC);
        return NO;
    }

    if (  fsync(fd) != 0  ) {      // make sure the data is on disk before it replaces the old file
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Unable to fsync '%s': %m", tmpPathC);
        *stdoutStringPtr = [*stdoutStringPtr stringByAppendingFormat: @"Unable to write '%s'\n", pathC];
        close(fd);
        unlink(tmpPathC);
        return NO;
    }

    if (  close(fd) != 0  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Unable to close '%s': %m", tmpPathC);
        *stdoutStringPtr = [*stdoutStringPtr stringByAppendingFormat: @"Unable to close '%s'\n", pathC];
        unlink(tmpPathC);
        return NO;
    }

    if (  rename(tmpPathC, pathC) != 0  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Unable to rename '%s' to '%s': %m", tmpPathC, pathC);
        *stdoutStringPtr = [*stdoutStringPtr stringByAppendingFormat: @"Unable to replace '%s'\n", pathC];
        unlink(tmpPathC);
        return NO;
    }

    asl_log(asl, log_msg, ASL_LEVEL_INFO, "Wrote %lu bytes to '%s'", (unsigned long)len, pathC);

    return YES;
}

static BOOL cvt_atou_safe(const char *str,
                          NSString * description,
                          unsigned * out,
                          NSString ** stdoutStringPtr,
                          aslclient  asl,
                          aslmsg     log_msg) {

    if (  str == NULL  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Invalid %s value. String pointer is NULL, probably could not covert from UTF-8", description.UTF8String);
        *stdoutStringPtr = [*stdoutStringPtr stringByAppendingFormat: @"Invalid %@ value. String pointer is NULL, probably could not covert from UTF-8", description];
        return FALSE;  // Error indicator
    }

    char *endptr;
    errno = 0;
    unsigned long val = strtoul(str, &endptr, 10);

    // Check for conversion errors
    if (   (errno == ERANGE)
        || (val > UINT_MAX)
        || (*endptr != '\0')  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Invalid %s value: '%s'", description.UTF8String, str);
        *stdoutStringPtr = [*stdoutStringPtr stringByAppendingFormat: @"Invalid %@ value: '%s'", description, str];
        return FALSE;  // Error indicator
    }

    *out = (unsigned)val;
    return TRUE;  // Success
}


static NSString * preprocessStartCommandWithPassword(NSString * rawCommand,
                                                     NSArray  * arguments,
                                                     NSString ** stdoutStringPtr,
                                                     aslclient  asl,
                                                     aslmsg     log_msg) {

    // Returns rawCommand after removing the password.
    //
    // Appends to *stdoutStringPtr with error messages, if any

#if OPENVPNSTART_ARG_MANAGEMENT_PASSWORD_IX != OPENVPNSTART_ARG_MAX_IX
#error OPENVPNSTART_ARG_MANAGEMENT_PASSWORD_IX_ != OPENVPNSTART_ARG_MAX_IX_. This routine assumes password is the last argument. (Ignore trailing "_".)
#endif

    //
    // Validate and get arguments
    //

    if (  arguments.count != OPENVPNSTART_ARG_MANAGEMENT_PASSWORD_IX + 1  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Wrong number of arguments");
        *stdoutStringPtr = [*stdoutStringPtr stringByAppendingString: @"Wrong number of arguments\n"];
        return nil;
    }

    // Make sure the rawCommand contains the correct number of \t characters, so we can remove it from rawCommand easily
    if (   (rawCommand.length < 1)
        || ([rawCommand componentsSeparatedByString: @"\t"].count != OPENVPNSTART_ARG_MANAGEMENT_PASSWORD_IX + 1)  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Internal error: preprocessStartCommandWithPassword: rawCommand does not match arguments");
        *stdoutStringPtr = [*stdoutStringPtr stringByAppendingString: @"Internal error: preprocessStartCommandWithPassword: rawCommand does not match arguments\n"];
        return nil;
    }

    NSString * cfgName  = arguments[1];
    NSString * password = arguments[OPENVPNSTART_ARG_MANAGEMENT_PASSWORD_IX];

    if (   (password.length == 0)
        || (cfgName.length  == 0)  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Empty argument(s)");
        *stdoutStringPtr = [*stdoutStringPtr stringByAppendingString: @"Empty argument(s)\n"];
        return nil;
    }

    //
    // Store the password in the .mip
    //

    NSString * code = arguments[OPENVPNSTART_ARG_CFG_LOC_CODE_IX];
    unsigned cfgLocCode = -1;
    if (  ! cvt_atou_safe(code.UTF8String, @"cfgLocCode", &cfgLocCode, stdoutStringPtr, asl, log_msg)  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Invalid cfgLocCode");
        *stdoutStringPtr = [*stdoutStringPtr stringByAppendingString: @"Invalid cfgLocCode\n"];
    }

    if (  ! storeMip(cfgName, cfgLocCode, password, stdoutStringPtr, asl, log_msg)  ) {
        // Don't process the "start" command because the password won't match the password in the .mip
        return nil;
    }

    //
    // Remove the password, not passing it to tunnelblick-helper.
    // It will be logged as "<management-password>"
    //

    NSRange r = [rawCommand rangeOfString: @"\t" options: NSBackwardsSearch];
    if (  r.location == NSNotFound  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Bad raw command string");
        *stdoutStringPtr = [*stdoutStringPtr stringByAppendingString: @"Bad raw command string\n"];
        return nil;
    }

    NSString * commandWithoutPassword = [rawCommand
                                         substringToIndex: r.location];

    return commandWithoutPassword;
}

static NSString * preprocessPathOfNewSecureItemContainingString(NSArray   * arguments,
                                                                NSString ** stdoutStringPtr,
                                                                aslclient   asl,
                                                                aslmsg      log_msg) {

    // Sets *stdoutStringPtr with error messages, if any, or the absolute path
    // of a newly-created, readable-only-by-root file containing string.

    //
    // Get arguments and validate them
    //
    if (  arguments.count != 2  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Wrong number of arguments");
        *stdoutStringPtr = [*stdoutStringPtr stringByAppendingString: @"Wrong number of arguments\n"];
        return nil;
    }

    NSString * stringToStore  = arguments[1];

    if (  stringToStore.length   != LENGTH_OF_MANAGEMENT_PASSWORD) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Management password is not the correct length");
        *stdoutStringPtr = [*stdoutStringPtr stringByAppendingString: @"Management password is not the correct length\n"];
        return nil;
    }

    //
    // Store the string in a new file
    //
    // If success, store path to file in *stdoutString
    // If failure, store error message in *stdoutString

    NSString * path = [L_AS_T_TEMP
                       stringByAppendingPathComponent: NSUUID.UUID.UUIDString];

    NSData * data = [stringToStore dataUsingEncoding: NSUTF8StringEncoding];

    if (  createFileAtPath(path, data, asl, log_msg)  ) {
        *stdoutStringPtr = path;
    } else {
        *stdoutStringPtr = @"Error: could not store the string";
    }

    //
    // Return nil to indicate there are no more commands to be executed
    //

    return nil;
}

static NSString * preprocessCommandsInRawCommand(NSString * rawCommand,
                                                 NSString ** stdoutStringPtr,
                                                 aslclient  asl,
                                                 aslmsg     log_msg) {

    // Appends to *stdoutStringPtr with error messages, if any

    //
    // Do preprocessing::
    //
    //      If the password argument to the "start" command is given, the password is removed (not logged
    //      or sent to tunnelblick-helper) and a .mip file containing the password is created or overwritten.
    //
    //      If the command is "pathOfNewSecureItemContainingString".
    //
    // A string with the command to be executed is returned, or nil if there is no command to do.

    NSArray  * arguments = [rawCommand componentsSeparatedByString: @"\t"];

    //
    // Preprocess "start" command with a management password option.
    //

    BOOL isStartCommand =  [arguments.firstObject isEqualToString: @"start"];
    BOOL isStartCommandWithManagementPassword = (   isStartCommand
                                                 && (arguments.count > OPENVPNSTART_ARG_MANAGEMENT_PASSWORD_IX)
                                                 );

    if ( isStartCommandWithManagementPassword  ) {
        return preprocessStartCommandWithPassword(rawCommand, arguments, stdoutStringPtr, asl, log_msg);
    }

    //
    // Preprocess "pathOfNewSecureItemContainingString" command.
    //

    BOOL PathOfNewSecureItemContainingString =  [arguments.firstObject isEqualToString: @"pathOfNewSecureItemContainingString"];
    if ( PathOfNewSecureItemContainingString  ) {
        return preprocessPathOfNewSecureItemContainingString(arguments, stdoutStringPtr, asl, log_msg);
    }

    //
    // No preprocessing to be done, have tunnelblick-helper process the command.
    //

    return rawCommand;
}

static BOOL get_request(char *       buffer,
                        const char * command_header,
                        int          filedesc,
                        time_t       requestSeconds,
                        aslclient    asl,
                        aslmsg       log_msg) {

    // Accumulate one request terminated by a single LF.
    //
    // On success, buffer contains a NUL-terminated C string with the
    // trailing LF removed. The caller must provide a buffer of at least
    // DAEMON_REQUEST_BUFFER_SIZE bytes.
    //
    // The maximum accepted request is MAX_DAEMON_REQUEST_SIZE bytes (including the LF).

    const size_t headerLength = strlen(command_header);
    size_t totalBytes = 0;

    // SO_RCVTIMEO is a per-read idle timer. A client that keeps sending
    // bytes that are not a newline restarts it. Cap the whole request.
    if (  requestSeconds < 1  ) {
        requestSeconds = TBD_CLIENT_REQUEST_SECONDS;
    }

    uint64_t deadlineNS = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    + (uint64_t)requestSeconds * NSEC_PER_SEC;

    for (;;) {

        uint64_t nowNS = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (  nowNS >= deadlineNS  ) {
            asl_log(asl, log_msg, ASL_LEVEL_ERR,
                    "Timed out waiting for a complete request");
            return NO;
        }

        uint64_t remainingNS = deadlineNS - nowNS;
        struct timeval remaining;
        remaining.tv_sec  = (time_t)(remainingNS / NSEC_PER_SEC);
        remaining.tv_usec = (suseconds_t)((remainingNS % NSEC_PER_SEC) / 1000);
        if (  remaining.tv_sec == 0  &&  remaining.tv_usec == 0  ) {
            remaining.tv_usec = 1;      // an all-zero timeval means "no timeout"
        }
        if (  0 != setsockopt(filedesc, SOL_SOCKET, SO_RCVTIMEO, &remaining, sizeof(remaining))  ) {
            asl_log(asl, log_msg, ASL_LEVEL_ERR, "setsockopt(SO_RCVTIMEO) failed; error = %m");
            return NO;
        }

        errno = 0;

        ssize_t nbytes = read(filedesc,
                              buffer + totalBytes,
                              DAEMON_REQUEST_BUFFER_SIZE - totalBytes);

        if ( nbytes > 0 ) {

            totalBytes += (size_t)nbytes;

            if ( totalBytes > MAX_DAEMON_REQUEST_SIZE ) {
                // Do not log the entire buffer: it may contain a management password.
                asl_log(asl, log_msg, ASL_LEVEL_ERR,
                        "Request started with '%s' but exceeded maximum length of %lu bytes.",
                        escapeNonPrintables(buffer, MIN(totalBytes, MAX_REQUEST_BYTES_TO_LOG)).UTF8String,
                        (unsigned long)MAX_DAEMON_REQUEST_SIZE);
                return NO;
            }

            // A request is complete only when its final byte is LF.
            if ( buffer[totalBytes - 1] == '\n' ) {
                break;
            }

            continue;
        }

        if ( nbytes == 0 ) {
            asl_log(asl, log_msg, ASL_LEVEL_ERR,
                    "Client closed connection before sending a complete request");
            return NO;
        }

        // nbytes < 0

        if ( errno == EINTR ) {
            continue;
        }

        if ( (errno == EAGAIN) || (errno == EWOULDBLOCK) ) {
            asl_log(asl, log_msg, ASL_LEVEL_ERR,
                    "Timed out waiting for a complete request");
            return NO;
        }

        asl_log(asl, log_msg, ASL_LEVEL_ERR,
                "Error from read(): %m");
        return NO;
    }

    // Don't allow \0 or \n in a request (except the \n which terminates the request)
    if (   (memchr(buffer, '\0', totalBytes) != NULL)
        || (memchr(buffer, '\n', totalBytes - 1) != NULL)  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR,
                "Request contains a NUL or an LF other than the terminating LF");
        return NO;
    }

    // Remove the trailing LF and NUL-terminate the request.
    buffer[totalBytes - 1] = '\0';

    // Ignore the request unless it begins with the expected header.
    if ( strncmp(buffer, command_header, headerLength) != 0 ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR,
                "Received %lu bytes but request did not start with a valid header.",
                (unsigned long)(totalBytes - 1));
        return NO;
    }

    // Ignore the request unless it is valid UTF-8.
    if ( [NSString stringWithUTF8String: buffer] == NULL ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR,
                "Received %lu bytes but they were not a valid UTF-8 string",
                (unsigned long)(totalBytes - 1));
        return NO;
    }

    return YES;
}

static BOOL sendResponseToRequest(int        status,
                                  NSString * stdoutString,
                                  NSString * stderrString,
                                  int        filedesc,
                                  aslclient  asl,
                                  aslmsg     log_msg) {

    // Send the status, stdout, and stderr to the client as a UTF-8-encoded string which is terminated by a \0.
    //
    // The header of the string consists of the signed status, the unsigned length of the stdout NSString,
    // the unsigned length of the stderr NSString, and a newline. (The numbers are each separated by one space.)
    //
    // The stdout string follows the header, the stderr string follows the stdout string, and a \0 follows that.
    //
    // Returns YES if everything was written, NO otherwise.
    // Does NOT close filedesc. The caller owns it and must close it exactly once.

    gResponseStarted = YES;

    if (  stdoutString == nil  ) { stdoutString = @""; }
    if (  stderrString == nil  ) { stderrString = @""; }

    NSString * header = [NSString stringWithFormat: @"%ld %lu %lu\n",
                         (long)status,
                         (unsigned long)[stdoutString length],
                         (unsigned long)[stderrString length]];

    NSData * headerData = [header       dataUsingEncoding: NSUTF8StringEncoding allowLossyConversion: YES];
    NSData * outData    = [stdoutString dataUsingEncoding: NSUTF8StringEncoding allowLossyConversion: YES];
    NSData * errData    = [stderrString dataUsingEncoding: NSUTF8StringEncoding allowLossyConversion: YES];

    if (   (headerData == nil)
        || (outData    == nil)
        || (errData    == nil)  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Could not encode the response as UTF-8");
        return NO;
    }

    NSMutableData * response = [NSMutableData dataWithCapacity: headerData.length + outData.length + errData.length + 1];
    [response appendData: headerData];
    [response appendData: outData];
    [response appendData: errData];

    const char nul = '\0';
    [response appendBytes: &nul length: 1];

    if (  ! writeAll(filedesc, response.bytes, response.length)  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Error writing the response to the client: %m");
        return NO;
    }

    return YES;
}

static BOOL processCommandWithTunnelblickHelperAndSendResponse(NSString * command,
                                                               uid_t      client_euid,
                                                               gid_t      client_egid,
                                                               int        filedesc,
                                                               aslclient  asl,
                                                               aslmsg     log_msg) {

    // Returns YES if should continue processing, NO if should stop

    NSArray * arguments = [command componentsSeparatedByString: @"\t"];

    // First word only, escaped and truncated: it is client-controlled and can be up to ~128 KB
    const char * firstWordC = [arguments.firstObject UTF8String];
    NSString * commandToDisplay = escapeNonPrintables(firstWordC, MAX_COMMAND_BYTES_TO_LOG);

    if (   (arguments.count > 1)
        || (   (firstWordC != NULL)
            && (strlen(firstWordC) > MAX_COMMAND_BYTES_TO_LOG))  ) {
        commandToDisplay = [commandToDisplay stringByAppendingString: @" ..."];
    }

    //
    // Process the command by calling tunnelblick-helper and sending its status and output to the client
    //

    // Set up to have tunnelblick-helper to do the work
    NSString * tunnelblickHelperPath;
    NSString * bundlePath = [[NSBundle mainBundle] bundlePath];
    if (  [[bundlePath lastPathComponent] isEqualToString: @"Resources"]  ) {
        tunnelblickHelperPath = [bundlePath stringByAppendingPathComponent: @"tunnelblick-helper"];
    } else if (  [[bundlePath pathExtension] isEqualToString: @"app"]  ) {
        tunnelblickHelperPath = [[[bundlePath stringByAppendingPathComponent: @"Contents"]
                                  stringByAppendingPathComponent: @"Resources"]
                                 stringByAppendingPathComponent: @"tunnelblick-helper"];
    } else {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Invalid bundlePath = '%s'", [bundlePath UTF8String]);
        sendResponseToRequest(OPENVPNSTART_TUNNELBLICKD_ERROR, @"", @"tunnelblickd: invalid installation path\n", filedesc, asl, log_msg);
        return NO;
    }

    NSString * stdoutString = @"";
    NSString * stderrString = @"";

    int status = runTool(client_euid, client_egid, gUserName, gUserHome, tunnelblickHelperPath, arguments, &stdoutString, &stderrString, asl, log_msg);

    if (  status != 0  ) {
        // Log the status from executing the command
        asl_log(asl, log_msg, ASL_LEVEL_NOTICE, "Status = %ld from tunnelblick-helper command '%s'", (long) status, [commandToDisplay UTF8String]);
    }

    sendResponseToRequest(status,
                          stdoutString,
                          stderrString,
                          filedesc,
                          asl,
                          log_msg);

    return ! gFatalIdentityError;    // NO means "stop", which main() already treats as goto done
}

static BOOL process_request(char *       buffer,
                            const char * command_header,
                            uid_t        client_euid,
                            gid_t        client_egid,
                            int          filedesc,
                            aslclient    asl,
                            aslmsg       log_msg) {

    // Returns YES if should continue processing, NO if should stop

    //        asl_log(asl, log_msg, ASL_LEVEL_DEBUG, "Received %lu bytes from client including a terminating NL: '%s'", (unsigned long)nbytes, buffer);

    //
    // Preprocess the raw command if it's a "start" command with a management password
    // and set "command" to a command for tunnelblick-helper, or nil to skip further processing.
    //
    // Preprocess the raw command if it's a "pathOfNewSecureItemContainingString" command.
    //
    // A stdoutString that starts with a "/"; is an absolute path output by pathOfNewSecureItemContainingString, it is passed back as stdout output
    // to the program that invoked tunnelblickd.
    //
    // If stdoutString isn't empty after the preprocessing and does not start with a "/", it is an error message that will be passed on
    // to the program that invoked tunnelblickd. (The error message has already been logged by tunnelblickd.)

    NSString * stdoutString = @"";
    NSString * stderrString = @"";
    OSStatus status = 0;

    const char * rawCommandC = buffer + strlen(command_header); // Skip over the header

    NSString * rawCommand = [NSString stringWithUTF8String: rawCommandC];
    if (  rawCommand.length == 0) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Nothing to do!");
        sendResponseToRequest(OPENVPNSTART_TUNNELBLICKD_ERROR, @"", @"tunnelblickd: nothing to do!\n", filedesc, asl, log_msg);
        return YES;
    }

    //
    // Preprocess the command if necessary
    //

    NSString * command = preprocessCommandsInRawCommand(rawCommand, &stdoutString, asl, log_msg);

    if (  ! command  ) {
        // Preprocessing was done or failed and there is no command to be sent to tunnelblick-helper.
        // If stdoutString isn't empty and doesn't start with a "/", it is an error message; output it, set status of -1, and finish
        if (   (stdoutString.length != 0)
            && ( ! [stdoutString hasPrefix: @"/"] )  ) {
            NSString * beginningOfRawCommand = escapeNonPrintables(rawCommandC, MAX_COMMAND_BYTES_TO_LOG);
            stdoutString = [stdoutString
                            stringByAppendingFormat: @"Error in command beginning with '%@'\n",
                            beginningOfRawCommand];
            asl_log(asl, log_msg, ASL_LEVEL_NOTICE, "Error in command beginning with '%s'",
                    beginningOfRawCommand.UTF8String);
            status = -1;
        }

        sendResponseToRequest(status,
                              stdoutString,
                              stderrString,
                              filedesc,
                              asl,
                              log_msg);

    } else {

        BOOL stop = ! processCommandWithTunnelblickHelperAndSendResponse(command,
                                                                         client_euid,
                                                                         client_egid,
                                                                         filedesc,
                                                                         asl,
                                                                         log_msg);
        if (  stop  ) {
            return NO;
        }
    }

    return YES;
}

int main(void) {

    NSAutoreleasePool * pool = [NSAutoreleasePool new];

    unsigned int event_count = 0;

    struct sigaction action;

    aslclient       asl           = NULL;
    aslmsg          log_msg       = NULL;
    int             retval        = EXIT_FAILURE;
    struct timespec idleTimeout = { TBD_IDLE_EXIT_DEFAULT_SECONDS, 0 };
    struct kevent   kev_init;
    struct kevent   kev_listener;
    launch_data_t   sockets_dict,
    checkin_response = NULL,
    checkin_request = NULL,
    listening_fd_array;
    size_t          i;
    int             kq;
    int filedesc = -1;

    static const char * command_header = TUNNELBLICKD_OPENVPNSTART_HEADER_C;

    // Create a new ASL log
    asl = asl_open("tunnelblickd", "Daemon", ASL_OPT_STDERR);
    if (  asl == NULL  ) {
        goto done;
    }
    log_msg = asl_new(ASL_TYPE_MSG);
    if (  log_msg == NULL  ) {
        goto done;
    }
    if (  asl_set(log_msg, ASL_KEY_SENDER, "tunnelblickd") != 0  ) {
        goto done;
    }

    asl_log(asl, log_msg, ASL_LEVEL_DEBUG, "Started tunnelblickd");

    // Ignore SIGPIPE errors writing to the socket
    if ( signal(SIGPIPE, SIG_IGN) == SIG_ERR ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR,
                "Could not ignore SIGPIPE: %m");
        goto done;
    }

    if (  ! sanityChecks(asl, log_msg)  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Terminating tunnelblickd because sanityChecks() failed");
        goto done;
    }

    if (  ! saveRootGroups(asl, log_msg)  ) {
        goto done;
    }

    if (  isFirstRunAfterBoot(asl, log_msg)  ) {

        // This is the first time tunnelblickd has run since a reboot:
        //
        //    (A) Re-enable each service listed in /L_AS_T/restore-secondary.txt, then delete the file.
        //
        //       (B) Restore IPv6 to "Automatic" for each service listed in /L_AS_T/restore-ipv6.txt, then delete the file.
        //
        //      (C) Delete everything in /Library/Application Support/Tunnelblick/expect-disconnect/
        //
        //      (D) Delete /Library/Application Support/Tunnelblick/shutting-down-computer.txt if it exists
        //
        // NOTE: If the daemon dies mid-restore, retries will not occur until the next reboot

        restoreSecondary(asl, log_msg);

        restoreIpv6(asl, log_msg);

        clearExpectedDisconnectFolder(asl, log_msg);

        removeShutdownFlagFile(asl, log_msg);
    }

    // Create a new kernel event queue that we'll use for our notification.
    // Note the use of the '%m' formatting character.
    // ASL will replace %m with the error string associated with the current value of errno.
    if (  -1 == (kq = kqueue())  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "kqueue(): %m");
        goto done;
    }

    // Don't give descendants access to kq
    if ( ! setFdCloexec(kq, asl, log_msg) ) {
        goto done;
    }

    // Register ourselves with launchd.
    if (  NULL == (checkin_request = launch_data_new_string(LAUNCH_KEY_CHECKIN))  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "launch_data_new_string(\"" LAUNCH_KEY_CHECKIN "\") Unable to create string.");
        goto done;
    }

    checkin_response = launch_msg(checkin_request);
    int launch_errno = errno;

    launch_data_free(checkin_request);   // always, whether or not launch_msg() succeeded
    checkin_request = NULL;

    if (  checkin_response == NULL  ) {
        errno = launch_errno;
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "launch_msg(\"" LAUNCH_KEY_CHECKIN "\") IPC failure: %m");
        goto done;
    }

    if (  LAUNCH_DATA_ERRNO == launch_data_get_type(checkin_response)  ) {
        errno = launch_data_get_errno(checkin_response);
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Check-in failed: %m");
        goto done;
    }

    // A valid launchd TimeOut, if present, replaces the default idle time (it may not be supplied on current macOS)
    launch_data_t timeoutValue = launch_data_dict_lookup(checkin_response, LAUNCH_JOBKEY_TIMEOUT);
    if (  timeoutValue != NULL  ) {
        if (  launch_data_get_type(timeoutValue) == LAUNCH_DATA_INTEGER  ) {
            long long seconds = launch_data_get_integer(timeoutValue);
            if (   (seconds >= TBD_IDLE_EXIT_MIN_SECONDS)
                && (seconds <= TBD_IDLE_EXIT_MAX_SECONDS)  ) {
                idleTimeout.tv_sec = (time_t)seconds;
            } else {
                asl_log(asl, log_msg, ASL_LEVEL_WARNING,
                        "Ignoring TimeOut of %lld (must be %d to %d); using %ld seconds",
                        seconds, TBD_IDLE_EXIT_MIN_SECONDS, TBD_IDLE_EXIT_MAX_SECONDS, (long)idleTimeout.tv_sec);
            }
        } else {
            asl_log(asl, log_msg, ASL_LEVEL_WARNING,
                    "Ignoring TimeOut because it is not an integer; using %ld seconds", (long)idleTimeout.tv_sec);
        }
    }

    if (  NULL == launch_data_dict_lookup(checkin_response, LAUNCH_JOBKEY_LABEL)  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "No label found");
        goto done;
    }

    // Retrieve the dictionary of Socket entries in the config file
    sockets_dict = launch_data_dict_lookup(checkin_response, LAUNCH_JOBKEY_SOCKETS);
    if (  NULL == sockets_dict  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "No sockets found on which to answer requests!");
        goto done;
    }

    if (  launch_data_dict_get_count(sockets_dict) > 1) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Too many sockets! This daemon supports only one socket.");
        goto done;
    }

    // Get the dictionary value from the key "Listener", as defined in the .plist file.
    listening_fd_array = launch_data_dict_lookup(sockets_dict, "Listener");
    if (  NULL == listening_fd_array  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "No socket named 'Listener' found in launchd .plist to answer requests on!");
        goto done;
    }

    // Initialize a new kernel event.  This will trigger when a connection occurs on our listener socket.
    for (  i = 0; i < launch_data_array_get_count(listening_fd_array); i++  ) {
        launch_data_t this_listening_fd = launch_data_array_get_index(listening_fd_array, i);
        int listening_fd = launch_data_get_fd(this_listening_fd);
        // Don't give descendants access to listening_fd
        if ( ! setFdCloexec(listening_fd, asl, log_msg) ) {
            goto done;
        }
        EV_SET(&kev_init, listening_fd, EVFILT_READ, EV_ADD, 0, 0, NULL);
        if (  -1 == kevent(kq, &kev_init, 1, NULL, 0, NULL)  ) {
            asl_log(asl, log_msg, ASL_LEVEL_ERR, "Error from kevent(): %m");
            goto done;
        }
    }

    launch_data_free(checkin_response);
    checkin_response = NULL;

    //    asl_log(asl, log_msg, ASL_LEVEL_DEBUG, "Initialization complete");

    // Set up SIGTERM handler
    action.sa_handler = signal_handler;
    sigemptyset(&action.sa_mask);
    action.sa_flags = 0;
    if (  sigaction(SIGTERM, &action, NULL)  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Failed to set signal handler for SIGTERM");
        goto done;
    }

    // Have kqueue report SIGTERM so it cannot be missed between loop iterations
    EV_SET(&kev_init, SIGTERM, EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
    if (  -1 == kevent(kq, &kev_init, 1, NULL, 0, NULL)  ) {
        asl_log(asl, log_msg, ASL_LEVEL_ERR, "Could not register SIGTERM with kqueue: %m");
        goto done;
    }

    // Loop processing kernel events.
    for (;;) {

        if (  event_count++ >= 100  ) {
            // After processing 100 events, force a new tunnelblickd process to avoid problems caused by memory leaks
            retval = EXIT_SUCCESS;
            goto done;
        }

        if (  gFatalIdentityError  ) {
            asl_log(asl, log_msg, ASL_LEVEL_ALERT, "Exiting because root identity could not be restored");
            retval = EXIT_FAILURE;
            goto done;
        }

        //
        // Per-loop initialization
        //

        [pool drain];
        pool = [NSAutoreleasePool new];

        char buffer[DAEMON_REQUEST_BUFFER_SIZE];

        // From the man page:
        //
        //      int
        //      kevent(int                     kq,
        //             const struct kevent *   changelist,
        //             int                     nchanges,
        //             struct kevent *         eventlist,
        //             int                     nevents,
        //             const struct timespec * timeout);

        //       The kevent(), kevent64() and kevent_qos() system calls return the number
        //       of events placed in the eventlist, up to the value given by nevents.
        //
        //       If an error occurs while processing an element of the changelist and there
        //       is enough room in the eventlist, then the event will be placed in the
        //       eventlist with EV_ERROR set in flags and the system error in data.
        //
        //       Otherwise, -1 will be returned, and errno will be set to indicate the
        //       error condition.
        //
        //       If the time limit expires, then kevent(), kevent64() and kevent_qos() return 0.

        // Get the next event from the kernel event queue.
        int n_events;
        if (  -1 == (n_events = kevent(kq, NULL, 0, &kev_listener, 1, &idleTimeout))  ) {
            if (  errno == EINTR  ) {
                continue;     // a signal interrupted the wait; SIGTERM arrives as an event
            }
            asl_log(asl, log_msg, ASL_LEVEL_ERR, "Error from kevent(): %m");
            goto done;
        } else if (  0 == n_events  ) {

            // If the current log file is too large, start it over
            asl_close(asl);
            asl = NULL;
            struct stat st;
            int stat_result = stat(TUNNELBLICKD_LOG_PATH_C, &st);
            if (  0 == stat_result  ) {
                if (  st.st_size > 100000  ) {
                    // Log file is large; replace any existing old log with it and start anew
                    rename(TUNNELBLICKD_LOG_PATH_C, TUNNELBLICKD_PREVIOUS_LOG_PATH_C);
                    asl_log(asl, log_msg, ASL_LEVEL_DEBUG, "Rolled the log without starting a new one");
                }
            }
            asl_log(asl, log_msg, ASL_LEVEL_DEBUG, "Nothing to do");
            retval = EXIT_SUCCESS;
            goto done;
        }
        //        asl_log(asl, log_msg, ASL_LEVEL_DEBUG, "Received n_events %d", n_events);

        // Act on the SIGTERM event
        if (  kev_listener.filter == EVFILT_SIGNAL  ) {
            asl_log(asl, log_msg, ASL_LEVEL_DEBUG, "SIGTERM received; exiting");
            retval = EXIT_SUCCESS;
            goto done;
        }

        // Accept an incoming connection.
        if (  -1 == (filedesc = accept(kev_listener.ident, NULL, NULL))  ) {
            asl_log(asl, log_msg, ASL_LEVEL_ERR, "Error from accept(): %m");
            continue; /* this isn't fatal */
        }
        //        asl_log(asl, log_msg, ASL_LEVEL_DEBUG, "Connection established");

        // Don't give descendants access to filedesc
        if ( ! setFdCloexec(filedesc, asl, log_msg) ) {
            close(filedesc);
            filedesc = -1;
            continue;
        }

        // Get the client's credentials
        uid_t client_euid;
        gid_t client_egid;
        if (  0 != getpeereid(filedesc, &client_euid, &client_egid)  ) {
            asl_log(asl, log_msg, ASL_LEVEL_ERR, "Could not obtain peer credentials from unix domain socket: %m; our uid = %lu; our euid = %lu; our gid = %lu; our egid = %lu",
                    (unsigned long)getuid(), (unsigned long)geteuid(), (unsigned long)getgid(), (unsigned long)getegid());
            close(filedesc); // this isn't fatal
            filedesc = -1;
            continue;
        } else {
            //            asl_log(asl, log_msg, ASL_LEVEL_DEBUG, "Peer euid = %lu; egid = %lu; our uid = %lu; our euid = %lu; our gid = %lu; our egid = %lu",
            //                    (unsigned long)client_euid, (unsigned long)client_egid, (unsigned long)getuid(), (unsigned long)geteuid(), (unsigned long)getgid(), (unsigned long)getegid());
            ;
        }

        // Get the client's username from the client's euid
        errno = 0;
        struct passwd *pw = getpwuid(client_euid);
        if (  pw == NULL  ) {
            asl_log(asl, log_msg, ASL_LEVEL_ERR, "getpwuid(%lu) failed; our uid = %lu; our euid = %lu; our gid = %lu; our egid = %lu; error might be %m",
                    (unsigned long)client_euid, (unsigned long)getuid(), (unsigned long)geteuid(), (unsigned long)getgid(), (unsigned long)getegid());
            sendResponseToRequest(OPENVPNSTART_TUNNELBLICKD_ERROR, @"", @"tunnelblickd: unknown user\n", filedesc, asl, log_msg);
            goto done;
        }

        gUserName = [NSString stringWithCString: pw->pw_name encoding: NSUTF8StringEncoding];
        if (  gUserName.length == 0  ) {
            asl_log(asl, log_msg, ASL_LEVEL_ERR, "Could not interpret client user name as UTF-8");
            sendResponseToRequest(OPENVPNSTART_TUNNELBLICKD_ERROR, @"", @"tunnelblickd: could not interpret username as UTF-8\n", filedesc, asl, log_msg);
            goto done;
        }

        gUserHome = [NSString stringWithCString: pw->pw_dir  encoding: NSUTF8StringEncoding];
        if (  gUserHome.length == 0  ) {
            asl_log(asl, log_msg, ASL_LEVEL_ERR, "Could not interpret client user home directory as UTF-8");
            sendResponseToRequest(OPENVPNSTART_TUNNELBLICKD_ERROR, @"", @"tunnelblickd: could not interpret userhome as UTF-8\n", filedesc, asl, log_msg);
            goto done;
        }

        // The idle kevent timeout does not apply to this accepted socket.
        // Without a receive timeout, a local client that connects and sends nothing
        // blocks this single-threaded daemon until the client closes.

        struct timeval readTimeout  = { TBD_CLIENT_REQUEST_SECONDS, 0 };
        struct timeval writeTimeout = { TBD_CLIENT_WRITE_SECONDS,   0 };

        if (  0 != setsockopt(filedesc, SOL_SOCKET, SO_RCVTIMEO, &readTimeout, sizeof(readTimeout))  ) {
            asl_log(asl, log_msg, ASL_LEVEL_ERR, "setsockopt(SO_RCVTIMEO) failed; error = %m");
            close(filedesc); // this isn't fatal
            filedesc = -1;
            continue;
        }

        // Set a write timeout, too.
        if ( 0 != setsockopt(filedesc, SOL_SOCKET, SO_SNDTIMEO, &writeTimeout, sizeof(writeTimeout)) ) {
            asl_log(asl, log_msg, ASL_LEVEL_ERR, "setsockopt(SO_SNDTIMEO) failed; error = %m");
            close(filedesc); // this isn't fatal
            filedesc = -1;
            continue;
        }

        // Don't allow SIGPIPE

        int noSigPipe = 1;

        if ( 0 != setsockopt(filedesc,
                             SOL_SOCKET,
                             SO_NOSIGPIPE,
                             &noSigPipe,
                             sizeof(noSigPipe)) ) {
            asl_log(asl, log_msg, ASL_LEVEL_ERR,
                    "setsockopt(SO_NOSIGPIPE) failed; error = %m");

            close(filedesc);
            filedesc = -1;
            continue;
        }

        BOOL stopDaemon = NO;
        gResponseStarted = NO;

        @try {
            BOOL ok = get_request(buffer, command_header, filedesc, TBD_CLIENT_REQUEST_SECONDS, asl, log_msg);
            if (  ok  ) {
                ok = process_request(buffer, command_header, client_euid, client_egid,
                                     filedesc, asl, log_msg);
                if (  ! ok  ) {
                    stopDaemon = YES;
                }
            }
        } @catch (NSException * e) {

            // Log the name and the stack, not -reason: a reason can embed request text,
            // which may include a management password.
            asl_log(asl, log_msg, ASL_LEVEL_ERR, "Exception '%s' while handling a request:\n%s",
                    e.name.UTF8String, [[[e callStackSymbols] description] UTF8String]);

            // If the exception hit while impersonating the client, get back to root first
            if (   (geteuid() != 0)
                || (getegid() != 0)  ) {
                if (  ! restoreRootIdentity(asl, log_msg)  ) {
                    gFatalIdentityError = YES;
                }
            }

            if (  ! gResponseStarted  ) {
                @try {
                    sendResponseToRequest(OPENVPNSTART_TUNNELBLICKD_ERROR,
                                          @"",
                                          @"tunnelblickd: internal error handling the request\n",
                                          filedesc, asl, log_msg);
                } @catch (NSException * ignored) {
                }
            }
        }

        if (   stopDaemon
            || gFatalIdentityError  ) {
            goto done;
        }

        if (  filedesc != -1  ) {
            close(filedesc);
            filedesc = -1;
        }

        // Continue processing requests
        //***************************************************************************************
        //***************************************************************************************
    }

done:

    if (  checkin_response != NULL  ) {
        launch_data_free(checkin_response);
    }

    if (  filedesc != -1  ) {
        close(filedesc);
    }

    if (  log_msg != NULL ) {
        asl_free(log_msg);
    }

    if (  asl != NULL ) {
        asl_close(asl);
    }

    [pool drain];

    return retval;
}
