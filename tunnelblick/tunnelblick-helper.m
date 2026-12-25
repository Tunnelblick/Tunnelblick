/*
 * Copyright 2004, 2005, 2006, 2007, 2008, 2009, 2010, 2011 Angelo Laub
 * Contributions by Dirk Theisen
 * Contributions by Jonathan K. Bullard Copyright 2010, 2011, 2012, 2013, 2014, 2015, 2017, 2018, 2019, 2021. All rights reserved.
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
 */

#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>
#import <IOKit/kext/KextManager.h>
#import <libkern/OSKextLib.h>
#import <sys/acl.h>
#import <sys/mount.h>
#import <sys/param.h>
#import <sys/stat.h>
#import <sys/sysctl.h>
#import <sys/types.h>
#import <sys/xattr.h>
#import <SystemConfiguration/SystemConfiguration.h>

#import "defines.h"
#import "ConfigurationParser.h"
#import "sharedRoutines.h"
#import "TBUpdaterShared.h"

#import "NSDate+TB.h"
#import "NSFileManager+TB.h"
#import "NSString+TB.h"
#import "NSTask+TB.h"


//**************************************************************************************************************************
NSAutoreleasePool   * pool           = nil;

NSString			* gConfigPath    = nil;     // Path to configuration file
//                                                 in ~/Library/Application Support/Tunnelblick/Configurations/
//                                                 or /Library/Application Support/Tunnelblick/Users/<username>/
//                                                 or /Library/Application Support/Tunnelblick/Shared
//                                                 or /Applications/XXXXX.app/Contents/Resources/Deploy
NSString			* gResourcesPath = nil;     // Path to Tunnelblick.app/Contents/Resources
NSString            * gDeployPath    = nil;     // Path to Tunnelblick.app/Contents/Resources/Deploy
NSString            * gStartArgs     = nil;     // String with an underscore-delimited list of the following arguments to openvpnstart's start
//                                              // subcommand: useScripts, skipScrSec, cfgLocCode, noMonitor, and bitMask

uid_t                 gUidOfUser     = 0;       // User's uid (or 0 if started via 'sudo'
gid_t                 gGidOfUser     = 0;       // User's gid (or 0 if started via 'sudo'
NSString            * gUserName      = nil;
NSString            * gUserHome      = nil;

int                   gPendingRootCounter = 0;  // Number of becomeRoot requests that are pending
//                                              //        incremented by becomeRoot, decremented by stopBeingRoot
//                                              //        when increments to one, become root
//                                              //        when decrements to zero, become non-root

NSString * gTemporaryDirectory = nil;			// Path to a temporary directory if one was created for this process, otherwise nil.
												// If not nil, the TMPDIR environment variable was set to this value and
												// the directory and its contents should be deleted upon exit from main().

NSFileManager * gFileMgr;                       // NSFileManager.defaultManager

//**************************************************************************************************************************

static void becomeRootToAccessPath(NSString * path, NSString * reason);

static void stopBeingRootToAccessPath(NSString * path);

//**************************************************************************************************************************

void appendLogWithoutTrailingLF(NSString * msg) {

    fprintf(stdout, "%s", msg.UTF8String);
}

void appendLog(NSString * msg) {

    appendLogWithoutTrailingLF([msg stringByAppendingString: @"\n"]);
}

static const char * fileSystemRepresentationOrNULL(NSString * s) {

	// Returns the fileSystemRepresentation of an NSString.
	// Returns "NULL" without raising an exception if the NSString is nil or the empty string.

	return (  0 == [s length]
			? "NULL"
			: [s fileSystemRepresentation]);
}

static void exitOpenvpnstart(OSStatus returnValue) {

    if (  gTemporaryDirectory  ) {
        becomeRootToAccessPath(gTemporaryDirectory, @"clean up temp directory");
        {

            [gFileMgr tbRemoveFileAtPath: gTemporaryDirectory handler: nil]; // Ignore errors; nothing can be done about them.

        }
        stopBeingRootToAccessPath( gTemporaryDirectory);
    }

    [pool drain];
    exit(returnValue);
}

static NSString * userName(void) {

    if (  gUserName  ) {
        return gUserName;
    }

    Log(@"Cannot run command without a non-root user");
    exitOpenvpnstart(-1);
    return nil;
}

static NSString * userHome(void) {

    if (  gUserHome  ) {
        return gUserHome;
    }

    Log(@"Cannot run command without a non-root user");
    exitOpenvpnstart(-1);
    return nil;
}

static void printUsageMessageAndExitOpenvpnstart(void) {
    const char * killStringC;
    if (  ALLOW_OPENVPNSTART_KILL  ) {
        killStringC =
        "./openvpnstart kill   processId\n"
        "               to terminate the 'openvpn' process with the specified processID\n\n";
    } else {
        killStringC = "";
    }

    const char * killAllStringC;
    if (  ALLOW_OPENVPNSTART_KILLALL  ) {
        killAllStringC =
        "./openvpnstart killall\n"
        "               to terminate all processes named 'openvpn'\n\n";
    } else {
        killAllStringC = "";
    }

    fprintf(stderr,
            "\n\nopenvpnstart usage:\n\n"

            "./openvpnstart checkSignature\n"
            "               to verify the application's signature using codesign\n\n"

            "./openvpnstart compareShadowCopy      displayName\n"
            "               to compare a private .ovpn, .conf, or .tblk with its secure (shadow) copy\n\n"

            "./openvpnstart connected  configName  cfgLocCode\n\n"
            "               to run the connected.sh script inside a .tblk.\n\n"

            "./openvpnstart copyUserItemToNewSecureItem     path\n"
            "               to create a new, unique, temporary copy of the filesystem item (file or directory) at 'path'.\n"
            "               The full path of the copy will be output to stdout.\n\n"
            "               NOTE: Copies the resolved targets of symlinks, not the links themselves.\n\n"

            "./openvpnstart deleteLog   configName   cfgLocCode\n"
            "               to delete all log files associated with the configuration\n\n"

            "./openvpnstart deleteLogs\n"
            "               to delete all log files that have the OPENVPNSTART_NOT_WHEN_COMPUTER_STARTS bit set in the bitmask encoded in their filenames.\n\n"

            "./openvpnstart down  configName  cfgLocCode  scriptNumber\n"
            "               to run Tunnelblick's scriptNumber down script\n\n"

            "./openvpnstart expectDisconnect flag filename\n"
            "               creates (flag = 1) or removes (flag = 0) file at /Library/Application Support/Tunnelblick/expect-disconnect/FILENAME\n\n"

            // killStringC is inserted here:
            "%s"
            
            // killAllStringC is inserted here:
            "%s"
            
            "./openvpnstart loadKexts     bitMask\n"
            "               to load .tun and .tap kexts\n\n"

            "./openvpnstart pathOfNewSecureItemContainingString     string\n"
            "               to store 'string' into a new, unique, temporary file readable only by root.\n\n"
            "               The full path of the copy will be output to stdout.\n\n"
            "               NOTE: This command is executed by tunnelblickd, not tunnelblick-helper.\n\n"

            "./openvpnstart pathOfNewSecureItemFromXML     xml\n"
            "               to create a new, unique, temporary copy of the filesystem item (file or directory) encoded as XML in 'xml'.\n"
            "               The full path of the copy will be output to stdout.\n\n"

            "./openvpnstart postDisconnect  configName  cfgLocCode\n\n"
            "               to run the post-disconnect.sh script inside a .tblk.\n\n"

            "./openvpnstart preDisconnect  configName  cfgLocCode\n\n"
            "               to run the pre-disconnect.sh script inside a .tblk.\n\n"

            "./openvpnstart printSanitizedConfigurationFile   configName   cfgLocCode\n"
            "               to print a configuration file with inline data (such as the data within <cert>...</cert>) removed.\n\n"

            "./openvpnstart printTunnelblickKextPolicy\n"
            "               Prints to stdout the output from the following command run as root:\n"
            "                      /usr/bin/sqlite3 -separator \"|\" -list /private/var/db/SystemPolicyConfiguration/KextPolicy \\\n"
            "                      \"select bundle_id, team_id, developer_name, allowed, flags from kext_policy where bundle_id like 'net.tunnelblick."
            // A '%' character is inserted here, as the ending to the printTunnelblickKextPolicy command
            "%c' ;\"\n\n"

            "./openvpnstart pruneSecureTemporaryFolder\n"
            "               to remove items in Tunnelblick's secure temporary folder (L_AS_T_TEMP) that were created more than 24 hours ago.\n\n"

            "./openvpnstart re-enable-network-services\n"
            "               to run Tunnelblick's re-enable-network-services.sh script\n\n"

            "./openvpnstart revertToShadow      displayName\n"
            "               to revert a private .ovpn, .conf, or .tblk to its secure (shadow) copy\n\n"

            "./openvpnstart safeRename      displayName     newDisplayName\n"
            "               to rename the secure (shadow) copy of a .tblk from a safe private configuration\n\n"

            "./openvpnstart reconnecting  configName  cfgLocCode\n\n"
            "               to run the reconnecting.sh script inside a .tblk.\n\n"

            "./openvpnstart route-pre-down  flags configName  cfgLocCode\n"
            "               to run Tunnelblick's client.route-pre-down.tunnelblick script.\n\n"
            "               If bit 0 of flags is 1, the '-k'  option is used to disable the network for expected disconnections.\n\n"
            "               If bit 1 of flags is 1, the '-ku' option is used to disable the network for expected disconnections.\n\n"

            "./openvpnstart safeDelete      displayName\n"
            "               to delete the secure (shadow) copy of a .tblk from a safe private configuration\n\n"

            "./openvpnstart safeUpdate      source-path     shadow-path\n"
            "               to do a safe update of a .tblk from source-path to shadow-path\n"
            "               source-path must be in L_AS_T_TEMP.\n\n"

            "./openvpnstart safeUpdateTest      source-path     shadow-path\n"
            "               tests if a 'safeUpdate' of a .tblk from source-path can be done to shadow-path\n"
            "               source-path must be in L_AS_T_TEMP.\n\n"

            "./openvpnstart scriptStatusForTblk     path\n"
            "               returns the status of any scripts in the configuration file in the .tblk at 'path'.\n\n"

            "./openvpnstart shuttingDownComputer\n"
            "               * Creates a file at /Library/Application Support/Tunnelblick/shutting-down-computer.txt\n"
            "               * Creates a file at /Library/Application Support/Tunnelblick/expect-disconnect/ALL\n\n"

            "./openvpnstart test\n"
            "               always returns success\n\n"

            "./openvpnstart unloadKexts   [bitMask]\n"
            "               to unload the .tun and .tap kexts\n\n"

            "./openvpnstart updateTunnelblick  updateSignature  username  versionAndBuildString  tunnelblickPidString\n\n"
            "               to update Tunnelblick from /Users/username/Library/Application Support/Tunnelblick/tunnelblick-update.zip.\n\n"

            "./openvpnstart start  configName mgtPort useScripts skipScrSec cfgLocCode noMonitor bitMask leasewatchOptions openvpnVersion password\n\n"
            "               to load the net.tunnelblick.tun and/or net.tunnelblick.tap kexts and start OpenVPN with the specified configuration file and options.\n"
            "               foo.tun kext will be unloaded before loading net.tunnelblick.tun, and foo.tap will be unloaded before loading net.tunnelblick.tap.\n"
            "               If the optional password is not present, an existing root-only .mip file is reused.\n\n"

            "Where:\n\n"

            "scriptNumber is an integer designating what down script to run. (0 = client.down.tunnelblick.sh; 1 = client.1.down.tunnelblick.sh, etc.\n\n"

            "processId  is the process ID of the openvpn process to kill\n\n"

            "configName is the name of the configuration file (a .conf or .ovpn file, or .tblk package)\n\n"

            "mgtPort    if bitMask bit 14 is 1 (i.e., from the GUI)\n"
            "              then mgtPort is the port number (1-65535) to use for managing the connection\n"
            "                   or 0 to use a free port (starting the search at port 1337).\n"
            "              else it is the port number (1-65535) to to start a search for a free port from.\n"
            "           The log file name includes an encoding of the configuration path and port number\n\n"

            "useScripts has four fields (weird, but backward compatible):\n"
            "           bit 0 is 0 to not run scripts when the tunnel goes up or down (scripts may still be used in the configuration file)\n"
            "                 or 1 to run scripts before connecting and after disconnecting (scripts in the configuration file will be ignored)\n"
            "                (The standard scripts are Tunnelblick.app/Contents/Resources/client.up.tunnelblick.sh & client.down.tunnelblick.sh,\n"
            "                 and client.route-pre-down.tunnelblick.sh if bits 2-7 are zero, but see the cfgLocCode option)\n"
            "           bit 1 is 0 to not use the 'openvpn-down-root.so' plugin\n"
            "                 or 1 to use the 'openvpn-down-root.so' plugin\n"
            "           bits 2-7 specify the script to use. If non-zero, they are converted to a digit, N, used as an added extension to the script file\n"
            "                    name, just before 'nomonitor' if it appears, otherwise just before '.up' or '.down'.\n\n"
            "           bits 8-11 specify the OpenVPN --verb level to set. If bits 8...11 == 12 (0x0C), the verb level is not set\n"
            "                     Note: bits 8-11 are ignored and the --verb level is set to 0 if logging is disabled in bitMask.\n\n"
            "           Examples: useScripts=1 means use client.up.tunnelblick.sh, client.down.tunnelblick.sh, and client.route-pre-down.tunnelblick.sh\n"
            "                     useScripts=3 means use client.up.osx.sh, client.down.osx.sh, and the 'openvpn-down-root.so' plugin "
            "                     useScripts=5 means use client.1.up.osx.sh and client.1.down.osx.sh\n"
            "                     useScripts=9 means use client.2.up.osx.sh and client.2.down.osx.sh\n"

            "skipScrSec is 1 to skip sending a '--script-security 2' argument to OpenVPN (versions before 2.1_rc9 don't implement it).\n\n"

            "cfgLocCode is 0 to use the standard folder (~/Library/Application Support/Tunnelblick/Configurations) for configuration and other files,\n"
            "              0 is no longer an accepted value. Private configurations may not be used by openvpnstart\n"
            "           or 1 to use the alternate folder (/Library/Application Support/Tunnelblick/Users/<username>)\n"
            "                for configuration files and the standard folder for other files,\n"
            "           or 2 to use the Deploy folder in Tunnelblick.app/Contents/Resources for configuration and other files,\n"
            "                and If 'useScripts' is not 0\n"
            "                    Then If .../Deploy/<configName>.up.sh   exists,           it is used instead of .../Resources/client.up.osx.sh,\n"
            "                     and If .../Deploy/<configName>.down.sh exists,           it is used instead of .../Resources/client.down.osx.sh\n"
            "                     and If .../Deploy/<configName>.route-pre-down.sh exists, it is used instead of .../Resources/client.route-pre-down.tunnelblick.sh\n"
            "           or 3 to use /Library/Application Support/Tunnelblick/Shared\n\n"

            "noMonitor  is 0 to monitor the connection for interface configuration changes\n"
            "           or 1 to not monitor the connection for interface configuration changes\n\n"

            "bitMask    contains a mask: bit  0 is 1 to unload/load net.tunnelblick.tun (bit 0 is the lowest ordered bit)\n"
            "                            bit  1 is 1 to unload/load net.tunnelblick.tap\n"
            "                            bit  2 is 1 to unload foo.tun\n"
            "                            bit  3 is 1 to unload foo.tap\n"
            "                            bit  4 is 1 to restore settings on a reset of DNS  to pre-VPN settings (restarts connection otherwise)\n"
            "                            bit  5 is 1 to restore settings on a reset of WINS to pre-VPN settings (restarts connection otherwise)\n"
            "                            bit  6 is 1 to indicate a TAP connection is being made; 0 to indicate a TUN connection is being made\n"
            "                            bit  7 is 1 to indicate the domain name should be prepended to the search domains if search domains are not set manually\n"
            "                            bit  8 is 1 to indicate the DNS cache should be flushed after each connection or disconnection\n"
            "                            bit  9 is 1 to indicate the 'redirect-gateway def1' option should be passed to OpenVPN\n"
            "                            bit 10 is 1 to indicate that logging should be disabled\n"
            "                            bit 11 is 1 to indicate the --mtu-test option should be added to the command line\n"
            "                            bit 12 is 1 to indicate that extra logging should be done by the up script\n"
            "                            bit 13 is 1 to indicate that the default domain ('openvpn') should not be used\n"
            "                            bit 14 is 1 to indicate that the program is not being started when the computer starts\n"
            "                            bit 15 is 1 to indicate that the up script should be started with --route-up instead of --up\n"
            "                            bit 16 is 1 to indicate that the up script should override manual network settings\n"
            "                            bit 17 is 1 to indicate that return from the 'up' script should be delayed until DHCP information has been received in a tap connection\n"
			"                            bit 18 is 1 to indicate that Internet access should not be waited for\n"
			"                            bit 19 is 1 to indicate that IPv6 should be enabled on TAP devices using DHCP\n"
            "                            bit 20 is 1 to indicate that IPv6 should be disabled in all enabled (active) network services for TUN connections\n"
			"                            bit 21 is 1 to indicate that the primary network service should be reset after disconnecting\n"
			"                            bit 22 is 1 to indicate that network access should be disabled after disconnecting\n"
			"                            bit 23 is 1 to indicate that the primary network service should be reset after disconnecting unexpectedly\n"
			"                            bit 24 is 1 to indicate that network access should be disabled after disconnecting unexpectedly\n"
            "                            Note: Bits 2 and 3 are ignored by the start subcommand (for which foo.tun and foo.tap are unloaded only as needed)\n\n"

            "leasewatchOptions is a string containing characters indicating options for leasewatch.\n\n"

            "           If the string starts with '-i', the leasewatch script will be used to monitor network settings.\n"
            "           in which case, it may be followed by any of the following characters in any order:\n"
            "           d - ignore Domain\n"
            "           a - ignore DomainAddresses\n"
            "           s - ignore SearchDomains\n"
            "           n - ignore NetBIOSName\n"
            "           g - ignore Workgroup\n"
            "           w - ignore WINSAddresses\n\n"

            "           If the string starts with '-p', the process-network-changes binary will be used to monitor network settings,\n"
            "           in which case, it may be followed by:\n"
            "                     a 't' followed by any of the following characters to restart for the corresponding change,\n"
            "              and/or a 'r' followed by any of the following characters to restore the post-VPN value for the corresponding change \n"
            "                     d - Domain changed to its pre-VPN value\n"
            "                     a - DomainAddresses changed to its pre-VPN value\n"
            "                     s - SearchDomains changed to its pre-VPN value\n"
            "                     n - NetBIOSName changed to its pre-VPN value\n"
            "                     g - Workgroup changed to some other value\n"
            "                     w - WINSAddresses changed to its pre-VPN value\n\n"
            "                     D - Domain changed to some other value\n"
            "                     A - DomainAddresses changed to some other value\n"
            "                     S - SearchDomains changed to some otherN value\n"
            "                     N - NetBIOSName changed to some other value\n"
            "                     G - Workgroup changed to some other value\n"
            "                     W - WINSAddresses changed to some other value\n\n"

            "openvpnVersion is a string with the name of the subfolder of /Applications/Tunnelblick.app/Contents/Resources/openvpn\n"
            "               that contains the openvpn and openvpn-down-root.so binaries to be used for the connection. The string may\n"
            "               contain only lower-case letters, hyphen, underscore, period, and the digits 0-9.\n"
            "               If not present, the lowest (in lexicographical order) subfolder of openvpn will be used.\n"

            "useScripts, skipScrSec, cfgLocCode, and noMonitor each default to 0.\n"
            "bitMask defaults to 0x03.\n\n"

            "If the configuration file's extension is '.tblk', the package is searched for the configuration file, and the OpenVPN '--cd'\n"
            "option is set to the path of the configuration's /Contents/Resources folder.\n\n"

            "The normal return code is 0. If an error occurs a message is sent to stderr and a non-zero value is returned.\n\n"

            "Tunnelblick must have been installed before openvpnstart can be used.\n\n"

            "For more information on using Deploy, see the Deployment wiki at https://tunnelblick.net/cCusDeployed.html\n"
            , killStringC, killAllStringC, '%');
    exitOpenvpnstart(OPENVPNSTART_RETURN_SYNTAX_ERROR);      // This exit code is used in the VPNConnection connect: method to inhibit display of this long syntax error message because it means there is an internal Tunnelblick error
}

NSString * messageForLog(int         status,
                         NSString ** stdOutPtr,
                         NSString ** stdErrPtr) {

    // Constructs a message for the log with any contents of stdOutStringPtr if status is nonzero,
    // and any contents of stdOutStringPtr.
    // Returns nil if the message would be of zero length.

    NSString * message = nil;

    if (   stdOutPtr
        && (status != EXIT_SUCCESS)
        && ([*stdOutPtr length] != 0)  )  {
        message = [NSString stringWithFormat: @"stdout = '%@'\n", *stdOutPtr];
    }

    if (   stdErrPtr
        && ([*stdErrPtr length] != 0)  ) {
        message = [NSString stringWithFormat: @"%@stderr = '%@'", (message ? message : @""), *stdErrPtr];
    }

    if (  message.length != 0  ) {
        return message;
    }

    return nil;
}

static void verifyRunningAsUser(void) {

    uid_t uidBefore  = getuid();
    uid_t euidBefore = geteuid();

    if (   (uidBefore  == 0)
        && (euidBefore == gUidOfUser)  ) {
        return;
    }

    Log(@"Must be running as user: getuid() = %d; geteuid() = %d; gUidOfUser = %d\nStack trace=\n%@",
        uidBefore, euidBefore, gUidOfUser, NSThread.callStackSymbols);
    exitOpenvpnstart(-1);
}

static void becomeRoot(NSString * reason) {

    // Returns as root; complains and exits if can't become root
    //
    // Nests properly, so after "becomeRoot, becomeRoot, stopBeingRoot" are still root until stopBeingRoot is called again
    //
    // Calls exit() instead of exitOpenvpnstart() because exitOpenvpnstart() calls becomeRoot() and we don't want to blow
    // up the stack with endless recursing. That means the temporary file will not be removed if becomeRoot() fails.

    uid_t uidBefore  = getuid();
    uid_t euidBefore = geteuid();

    // Assume we succeed. Errors that call exit() need not decrement because they exit the program, making the counter irrelevant
    gPendingRootCounter++;

	if (   (uidBefore  == 0)
		&& (euidBefore == 0)  ) {

		// Are root already
		return;
	}

    // Not root yet
    if (   (uidBefore  != 0)
        || (euidBefore != gUidOfUser)  ) {
        Log(@"becomeRoot (%@) Not root and not non-root: getuid() = %d; geteuid() = %d; gUidOfUser = %d",
            reason, uidBefore, euidBefore, gUidOfUser);
        exit(-1);
    }

    int result = seteuid(0);

    if (  result != 0  ) {
        Log(@"Unable to becomeRoot (%@): seteuid(0) returned %d. getuid() = %d; geteuid() = %d; prior getuid() = %d; prior geteuid() = %d; gUidOfUser = %d",
            reason, result, getuid(), geteuid(), uidBefore, euidBefore, gUidOfUser);
        exit(-1);
    }

    // Verify successful privilege change
    if (   (getuid()  != 0)
        || (geteuid() != 0)  ) {
        Log(@"Unable to becomeRoot (%@): seteuid(0) returned %d but getuid() = %d; geteuid() = %d; prior getuid() = %d; prior geteuid() = %d; gUidOfUser = %d",
            reason, result, getuid(), geteuid(), uidBefore, euidBefore, gUidOfUser);
        exit(-1);
    }
}

static void stopBeingRoot(void) {

    // Returns as the original user; complains and exits if can't
    //
    // Calls exit() instead of exitOpenvpnstart() because exitOpenvpnstart() call stopBeingRoot() and we don't want to blow
    // up the stack with endless recursing. That means the temporary file will not be removed if stopBeingRoot() fails.

    uid_t uidBefore  = getuid();
    uid_t euidBefore = geteuid();

    if (  gPendingRootCounter < 1  ) {
        Log(@"Unable to stopBeingRoot because gPendingRootCounter = %d. getuid() = %d; geteuid() = %d; gUidOfUser = %d",
                gPendingRootCounter, uidBefore, euidBefore, gUidOfUser);
        exit(-1);
    }

    // Assume we succeed. Errors that call exit() need not increment because they exit the program, making the lock irrelevant.
    gPendingRootCounter--;

	if (   (uidBefore == 0)
		&& (euidBefore == 0)  ) {

        // Are root

        // If we were root _before_ the last call to becomeRoot, do nothing
        if (  gPendingRootCounter > 0  ) {
            return;
        }

		int result = setuid(0);
		if (  result < 0  ) {
			Log(@"Unable to stopBeingRoot: setuid(0) returned %d; getuid() = %d; geteuid() = %d; prior getuid() = %d; prior geteuid() = %d; gUidOfUser = %d",
					result, getuid(), geteuid(), uidBefore, euidBefore, gUidOfUser);
			exit(-1);
		}

		result = seteuid(gUidOfUser);
		if (  result < 0  ) {
			Log(@"Unable to stopBeingRoot: seteuid(%d) returned %d; getuid() = %d; geteuid() = %d; prior getuid() = %d; prior geteuid() = %d",
                gUidOfUser, result, getuid(), geteuid(), uidBefore, euidBefore);
			exit(-1);
		}

        if (   (getuid()  != 0)
            || (geteuid() != gUidOfUser)  ) {
            Log(@"Unable to stopBeingRoot: after setuid(0) then seteuid(%d): getuid() = %d; geteuid() = %d; prior getuid() = %d; prior geteuid() = %d",
                gUidOfUser, getuid(), geteuid(), uidBefore, euidBefore);
            exit(-1);
        }
    } else {
        Log(@"Unable to stopBeingRoot because already are not root: getuid() = %d; geteuid() = %d; prior getuid() = %d; prior geteuid() = %d; gUidOfUser = %d",
            getuid(), geteuid(), uidBefore, euidBefore, gUidOfUser);
        exit(-1);
    }
}

static void becomeRootToAccessPath(NSString * path, NSString * reason) {

    if (  [path hasPrefix: L_AS_T] ) {
        becomeRoot(reason);
    }
}

static void stopBeingRootToAccessPath(NSString * path) {
    if (  [path hasPrefix: L_AS_T] ) {
        stopBeingRoot();
    }
}

static BOOL fileExistsForRootAtPath(NSString * path) {

    BOOL exists;

    becomeRootToAccessPath(path, [NSString stringWithFormat: @"check file exists: %@", [path lastPathComponent]]);
    {

        exists = [gFileMgr regularFileWithExactNameExistsAtPath: path];

    }
    stopBeingRootToAccessPath(path);

    return exists;
}

static BOOL folderExistsForRootAtPath(NSString * path) {

    BOOL exists;
    BOOL isDir;

    becomeRootToAccessPath(path, [NSString stringWithFormat: @"check folder exists: %@", [path lastPathComponent]]);
    {

        exists = [gFileMgr fileExistsAtPath: path isDirectory: &isDir];

    }
    stopBeingRootToAccessPath(path);

    if (   exists
        && ( ! isDir)  ) {
        Log(@"Must be a directory: %@", path);
        exitOpenvpnstart(-1);
    }
    return exists;
}

static NSString * stringFromUTF8CString(const char * arg) {

    NSString * s = [NSString stringWithUTF8String: arg];
    if (  ! s  ) {
        Log(@"Argument is not a UTF-8 string: '%s'", arg);
        exitOpenvpnstart(-1);
    }

    return s;
}

static void errorExitIfDotDotOrSymlinkInPath(NSString * path) {

    NSArray * components = [path pathComponents];
    if (  [components containsObject: @".."]  ) {
        Log(@"Apparent attack detected: '..' component found in '%@'",path);
        exitOpenvpnstart(-1);
    }

    NSString * curPath = path;
    while (   (curPath.length != 0)
           && ! [curPath isEqualToString: @"/"]  ) {
        if (  [gFileMgr fileExistsAtPath: curPath]  ) {
            NSDictionary * fileAttributes = [gFileMgr tbFileAttributesAtPath: curPath traverseLink: NO];
            if (  [[fileAttributes objectForKey: NSFileType] isEqualToString: NSFileTypeSymbolicLink]  ) {
                Log(@"Apparent symlink attack detected: Symlink is at %@, full path being tested is %@", curPath, path);
                exitOpenvpnstart(-1);
            }
        }

        curPath = [curPath stringByDeletingLastPathComponent];
    }
}

static const char * fileSystemRepresentation(NSString * path) {

    if (  ! path  ) {
        Log(@"Called fileSystemRepresentation with a nil argument");
        exitOpenvpnstart(-1);
    }

    // The NSString "fileSystemRepresentation" method throws an exception if the path is empty or has characters that can't be
    // represented in the file system's encoding, so we catch that exception here and fail.

    const char * fsr = NULL;

    @try {
        fsr = [path fileSystemRepresentation];
    }
    @catch (NSException * e) {
        Log(@"Exception occurred in fileSystemRepresentation('%@'): %@", path, e);
        exitOpenvpnstart(-1);
    }

    return fsr;
}

static BOOL isOnNosuidVolume(NSString * path) {

    const char * pathC = fileSystemRepresentation(path);
    struct statfs stats_buf;
    if (  0 == statfs(pathC, &stats_buf)  ) {
        if (  (stats_buf.f_flags & MNT_NOSUID) != 0  ) {
            Log(@"%@ is on a NOSUID volume", path);
            return TRUE;
        }
    } else {
        Log(@"statfs on %@ failed; cannot check if volume is NOSUID\nError was %ld: '%s'", path, (unsigned long)errno, strerror(errno));
        return TRUE;
    }

    return FALSE;
}

//**************************************************************************************************************************

static BOOL pathComponentIsNotSecure(NSString * path, mode_t permissionsIfNot002) {

	static NSMutableArray * secureComponentsCache = nil;  // cache containing components known to be secure
    //                                                    // entries are strings: "permissionsIfNot002;path"

	NSString * cacheString = [NSString stringWithFormat: @"%ld;%@", (unsigned long) permissionsIfNot002, path];

	if (  ! secureComponentsCache  ) {
		secureComponentsCache = [[NSMutableArray alloc] initWithCapacity: 100]; // Never dealloc this
	} else if (  [secureComponentsCache containsObject: cacheString] ) {
		return NO;
	}

    BOOL nosuid;
    NSDictionary * attributes;

    becomeRootToAccessPath(path, [NSString stringWithFormat: @"check path component secure: %@", path]);
    {

        nosuid = isOnNosuidVolume(path);
        attributes = [gFileMgr tbFileAttributesAtPath: path traverseLink: NO];

    }
    stopBeingRootToAccessPath(path);

    if (  nosuid  ) {
        return YES;
    }

    if (  ! attributes  ) {
        Log(@"%@ does not have attributes (!)\nError was: %s", path, strerror(errno));
        return YES;
    }

    if (  [attributes fileType] == NSFileTypeSymbolicLink  ) {
        Log(@"%@ is a symlink", path);
        return YES;
    }

    unsigned long owner = [[attributes objectForKey: NSFileOwnerAccountID] unsignedLongValue];
    if (  owner != 0  ) {
        Log(@"%@ owner is %ld, not 0", path, owner);
        return YES;
    }

    unsigned long groupOwner = [[attributes objectForKey: NSFileGroupOwnerAccountID] unsignedLongValue];
    if (   (groupOwner != 0)
		&& (groupOwner != ADMIN_GROUP_ID)  ) {
        Log(@"%@ group owner is %ld, not 0 or %ld", path, groupOwner, (long) ADMIN_GROUP_ID);
        return YES;
    }

    mode_t perms = (mode_t) [[attributes objectForKey: NSFilePosixPermissions] shortValue];
    if (  permissionsIfNot002 == 0  ) {
        if (  (perms & S_IWOTH) != 0   ) {
            Log(@"%@ is writable by other (permissions = 0%lo)", path, (long) perms);
            return YES;
        }
    } else {
        if (   (perms != permissionsIfNot002)
			&& (   (permissionsIfNot002 != 0755) // On macOS 10.4, kextload/kextunload permissions are 0555 instead of 0755
				|| (perms != 0555)               // On macOS 10.7 & lower, killall permissions are 0555 instead of 0755
				|| (   ( ! [[path lastPathComponent] isEqualToString: @"kextload"  ] )
					&& ( ! [[path lastPathComponent] isEqualToString: @"kextunload"] )
					&& ( ! [[path lastPathComponent] isEqualToString: @"killall"   ] )
					)
				)
			) {
            Log(@"%@ permissions are 0%lo; they should be 0%lo", path, (long) perms, (long) permissionsIfNot002);
            return YES;
        }
    }

/* Too much variation to implement these (for now) MAY NEED becomeRoot/stopBeingRoot

    const char namebuff[1000];
    size_t size = sizeof(namebuff);
    size_t resultSize = listxattr(pathC, (char *) namebuff, size, XATTR_NOFOLLOW);
    if (  resultSize != 0  ) {
        NSMutableString * extendedAtts = [NSMutableString stringWithCapacity: size*2];
        char * p = (char *) namebuff;
        while (  (unsigned long) p < resultSize) {
            [extendedAtts appendFormat: @"\n%@", p];
            p += strlen(p)+1;
        }
        Log(@"%@ has the following extended attributes:%@", pathC, extendedAtts);
        return YES;  // has extended attributes
    }

    acl_t acl = acl_get_file(pathC, ACL_TYPE_EXTENDED);
    if (  acl == (acl_t)NULL  ) {
        Log(@"%@ is secure", pathC);
        return YES;
    }
    char * aclText = acl_to_text(acl, NULL);
    if (  strcmp(aclText, "0: group:everyone deny delete") != 0  ) {
        Log(@"%@ has the following ACL:\n%@", pathC, aclText);
        if (  acl_free(acl)  ) {
            Log(@"acl_free returned a non-zero result");
        }
        return YES; // has unrecognized ACL
    }
    if (  acl_free(acl)  ) {
        Log(@"acl_free returned a non-zero result");
        return YES;
    }
 */

	[secureComponentsCache addObject: cacheString];
    return NO;
}

static BOOL pathIsNotSecure(NSString * path, mode_t terminusPermissions) {

    BOOL noSuid;

    becomeRootToAccessPath(path, [NSString stringWithFormat: @"check for noSuid: %@", path]);
    {

        noSuid = isOnNosuidVolume(path);

    }
    stopBeingRootToAccessPath(path);

    if (  noSuid  ) {
        return YES;
    }

#ifdef TBDebug
	if (  [path hasPrefix: [gResourcesPath stringByAppendingString: @"/"]]  ) {
		// Debugging and path is within the app
		// Verify only that the path itself is secure: owned by root:wheel with no user write permissions
        if (  pathComponentIsNotSecure(path, terminusPermissions)  ) {
			Log(@"pathIsNotSecure: pathComponentIsNotSecure(%@, 0%lo)",
					path,
					(long) terminusPermissions);
            return YES;
        }

		return NO;	// the path itself is secure (but perhaps not ancestors)
	}

	// Debugging, but not within the app, so fall through to do full testing
#endif

    // Verify that the path is secure: it and all ancestors are owned by root:wheel with no user write permissions
    NSArray  * pathComponents = [path componentsSeparatedByString: @"/"];

    unsigned nComponents = [pathComponents count];
    if (  nComponents == 0  ) {
		Log(@"pathIsNotSecure: nComponents == 0");
        return YES;
    }

    if (  ! [[pathComponents objectAtIndex: 0] isEqualToString: @""]  ) {
		Log(@"pathIsNotSecure: 1st component != '/'\n%@", [pathComponents objectAtIndex: 0]);
        return YES;
    }

    NSMutableString * pathSoFar = [NSMutableString stringWithCapacity: [path length]];
    unsigned i;
    for (i=1; i<nComponents; i++) {
        [pathSoFar appendFormat: @"/%@", [pathComponents objectAtIndex: i]];
        if (  pathComponentIsNotSecure(pathSoFar,
                                       (i == (nComponents - 1))
                                       ? terminusPermissions
                                       : 0)  ) {
			Log(@"pathIsNotSecure: pathComponentIsNotSecure(%@, 0%lo)",
					pathSoFar,
					(i == (nComponents - 1))
					? (long) terminusPermissions
					: 0L);
            return YES;
        }
    }

    return  NO;
}

static void exitIfPathIsNotSecure(NSString * path, mode_t permissions, OSStatus statusToReturnIfNotSecure) {
    if (  pathIsNotSecure(path, permissions)  ) {
        Log(@"%@ is not secured", path);
        exitOpenvpnstart(statusToReturnIfNotSecure);
    }
}

static void exitIfNotRootWithPermissions(NSString * fPath, mode_t permsShouldHave) {
	// Exits if file doesn't exist, or does not have the specified ownership and permissions

    BOOL noSuid;

    becomeRootToAccessPath(fPath, [NSString stringWithFormat: @"check for noSuid: %@", fPath]);
    {

        noSuid = isOnNosuidVolume(fPath);

    }
    stopBeingRootToAccessPath(fPath);

    if (  noSuid  ) {
        exitOpenvpnstart(-1);
    }

    if (  ! fileExistsForRootAtPath(fPath)  ) {
        Log(@"File does not exist: %@", fPath);
        exitOpenvpnstart(-1);
    }

    NSDictionary *fileAttributes;

    becomeRootToAccessPath(fPath, [NSString stringWithFormat: @"check ownership/permissions of %@", [fPath lastPathComponent]]);
    {

        fileAttributes = [gFileMgr tbFileAttributesAtPath:fPath traverseLink:YES];

    }
    stopBeingRootToAccessPath(fPath);

    unsigned long perms     =  [fileAttributes filePosixPermissions];
    unsigned long fileOwner = [[fileAttributes fileOwnerAccountID]      unsignedLongValue];
    unsigned long fileGroup = [[fileAttributes fileGroupOwnerAccountID] unsignedLongValue];

    if (   (perms == (unsigned long) permsShouldHave)
        && (fileOwner == 0UL)
        && (fileGroup == 0UL)  ) {
        return;
    }

    Log(@"File %@ has permissions: 0%lo and is owned by %ld:%ld and should have permissions 0%lo and be owned by 0:0",
            fPath,
            perms, fileOwner, fileGroup,
            (long) permsShouldHave);
    exitOpenvpnstart(-1);
}

static void exitIfTblkNeedsRepair(void) {
    // There is a SIMILAR function in MenuController: needToSecureFolderAtPath
    //
    // There is a SIMILAR function in sharedRoutines: secureOneFolder, that SECURES a folder and can be used on a .tblk
    //
    //
    // NOTES: THIS ROUTINE DOES NOT DEAL WITH PRIVATE CONFIGURATIONS, since you can't connect them
    //        THIS ROUTINE DOES NOT DEAL WITH forced-preferences.plist or .executable files, since they can't appear inside a .tblk that can be connected
    //

    // If it isn't an existing folder, then it can't be secured!
    if (  ! folderExistsForRootAtPath(gConfigPath)  ) {
        Log(@"Configuration file does not exist: %@", gConfigPath);
        exitOpenvpnstart(-1);
    }

    // Permissions:
    mode_t folderPerms         = PERMS_SECURED_FOLDER;
    mode_t rootScriptPerms     = PERMS_SECURED_ROOT_SCRIPT;
	mode_t userScriptPerms     = PERMS_SECURED_USER_SCRIPT;
    mode_t publicReadablePerms = PERMS_SECURED_READABLE;
    mode_t otherPerms          = PERMS_SECURED_OTHER;

    exitIfPathIsNotSecure(gConfigPath, folderPerms, OPENVPNSTART_RETURN_CONFIG_NOT_SECURED_ERROR);

    becomeRootToAccessPath(gConfigPath, [NSString stringWithFormat: @"check if needs repair: %@", [gConfigPath lastPathComponent]]);
    {

        NSString * file;
        NSDirectoryEnumerator * dirEnum = [gFileMgr enumeratorAtPath: gConfigPath];
        BOOL isDir;

        while (  (file = [dirEnum nextObject])  ) {
            NSString * filePath = [gConfigPath stringByAppendingPathComponent: file];
            NSString * ext = [file pathExtension];

            if (   [gFileMgr fileExistsAtPath: filePath isDirectory: &isDir]
                && isDir  ) {

                exitIfPathIsNotSecure(filePath, folderPerms, OPENVPNSTART_RETURN_CONFIG_NOT_SECURED_ERROR);

            } else if ( [ext isEqualToString:@"sh"]  ) {
                exitIfPathIsNotSecure(filePath,
                                      (shouldRunScriptAsUserAtPath(file) ? userScriptPerms : rootScriptPerms),
                                      OPENVPNSTART_RETURN_CONFIG_NOT_SECURED_ERROR);

            } else if (   [ext isEqualToString: @"strings"]
                       || [[file lastPathComponent] isEqualToString:@"Info.plist"]  ) {
                exitIfPathIsNotSecure(filePath, publicReadablePerms, OPENVPNSTART_RETURN_CONFIG_NOT_SECURED_ERROR);

            } else {
                exitIfPathIsNotSecure(filePath, otherPerms, OPENVPNSTART_RETURN_CONFIG_NOT_SECURED_ERROR);
            }
        }

    }
    stopBeingRootToAccessPath(gConfigPath);
}

static void exitIfOvpnNeedsRepair(void) {
    // If it isn't an existing file, then it can't be secured!
    if (  ! fileExistsForRootAtPath(gConfigPath)  ) {
        Log(@"Configuration file does not exist: %@", gConfigPath);
        exitOpenvpnstart(-1);
    }

    exitIfPathIsNotSecure(gConfigPath, PERMS_SECURED_OTHER, OPENVPNSTART_RETURN_CONFIG_NOT_SECURED_ERROR);
}

static BOOL okToRunAsRootInAppResources(NSString * path, NSString * resourcesPath) {

    // Try in Deploy first, then in Tunnelblick.app Resources
    NSRange r = [path rangeOfString: [resourcesPath stringByAppendingString: @"/Deploy/"]];
    if (  r.location != 0  ) {
        r = [path rangeOfString: [resourcesPath stringByAppendingString: @"/"]];
    }
    if (  r.location != 0  ) {
        return NO;
    }

    NSString * restOfPath = [path substringFromIndex: r.length];
    NSArray * allowedScripts = @[@"client.down.tunnelblick.sh",
                                 @"client.1.down.tunnelblick.sh",
                                 @"client.2.down.tunnelblick.sh",
                                 @"client.3.down.tunnelblick.sh",
                                 @"client.4.down.tunnelblick.sh",
                                 @"client.5.down.tunnelblick.sh",
                                 @"client.route-pre-down.tunnelblick.sh",
                                 @"re-enable-network-services.sh"];
    if (  [allowedScripts containsObject: restOfPath]  ) {
        return YES;
    }

    NSArray * rest = [restOfPath componentsSeparatedByString: @"/"];
    if (   (rest.count == 3)
        && [rest[0] isEqualToString: @"openvpn"]
        && [rest[1] hasPrefix:       @"openvpn-"]
        && [rest[2] isEqualToString: @"openvpn"]  ) {
        return YES;
    }

    return NO;
}

static void exitIfPathShouldNotBeRunAsRoot(NSString * path) {

    // We allow only certain programs to be run as root. These are:
    //    * Scripts and copies of OpenVPN built into Tunnelblick (perhaps in Deploy)
    //    * Certain system programs such as kextunload and arch
    //    * User-supplied copies of OpenVPN in L_AS_T_OPENVPN
    //    * User-supplied scripts inside a .tblk that is located in a shadow, shared, or deployed configuration folder
    //
    // This routine only checks the path string itself. It does not verify there are no symlinks

#ifdef TBDebug

    (void)path;

#else
    if (  [path isEqualToString: @"INVALID"]  ) {
        goto notOkay;
    }

    if (  okToRunAsRootInAppResources(path, [APPLICATIONS_TB_APP stringByAppendingPathComponent: @"Contents/Resources"])  ) {
        goto okay;
    }

    if (  okToRunAsRootInAppResources(path, [L_AS_T_TB_APP stringByAppendingPathComponent: @"Contents/Resources"])  ) {
        goto okay;
    }

    if (   [path isEqualToString: TOOL_PATH_FOR_ARCH      ]
        || [path isEqualToString: TOOL_PATH_FOR_CODESIGN  ]
        || [path isEqualToString: TOOL_PATH_FOR_KEXTSTAT  ]
        || [path isEqualToString: TOOL_PATH_FOR_KILLALL   ]
        || [path isEqualToString: TOOL_PATH_FOR_SQLITE3   ]
        || [path isEqualToString: TOOL_PATH_FOR_KEXTUNLOAD]
        ) {
        goto okay;
    }

    if (   [path hasPrefix: [L_AS_T_OPENVPN stringByAppendingString: @"/"]]
        && [path hasSuffix: @"/openvpn"]  ) {
        goto okay;
    }

    if (   (   [path hasSuffix: @".tblk/Contents/Resources/pre-connect.sh"      ]
            || [path hasSuffix: @".tblk/Contents/Resources/pre-disconnect.sh"   ]
            || [path hasSuffix: @".tblk/Contents/Resources/post-tun-tap-load.sh"]
            || [path hasSuffix: @".tblk/Contents/Resources/connected.sh"        ]
            || [path hasSuffix: @".tblk/Contents/Resources/reconnecting.sh"     ]
            || [path hasSuffix: @".tblk/Contents/Resources/post-disconnect.sh"  ]
            )
        && (   (   (gUidOfUser != 0)    // Allow shadow to run as root only if have a non-root username
                && [path hasPrefix: [[L_AS_T_USERS
                                      stringByAppendingPathComponent: userName()]
                                     stringByAppendingString: @"/"] ])
            || [path hasPrefix: [L_AS_T_SHARED stringByAppendingString: @"/"]]
            || [path hasPrefix: [APPLICATIONS_TB_APP stringByAppendingPathComponent: @"Contents/Resources/Deploy/"]]
            || [path hasPrefix: [L_AS_T_TB_APP stringByAppendingPathComponent: @"Contents/Resources/Deploy"]]
            )  ) {
        goto okay;
    }

notOkay:

    Log(@"Path %@ may not be run as root", path);
    exitOpenvpnstart(-1);
    return;

okay:

    if (  ! fileExistsForRootAtPath(path)  ) {
		Log(@"File %@ does not exist", path);
		exitOpenvpnstart(-1);
	}

#endif

}

//**************************************************************************************************************************
static NSString * newTemporaryDirectoryPathInTunnelblickHelper(void) {

    NSString * itemName = [@"Temp-" stringByAppendingString: NSUUID.UUID.UUIDString];
    NSString * tempPath = [L_AS_T_TEMP stringByAppendingPathComponent: itemName];

    becomeRootToAccessPath(tempPath, @"Create temporary directory");
    {

        int result = mkdir(tempPath.fileSystemRepresentation, PERMS_SECURED_FOLDER);
        if (  result != 0  ) {
            Log(@"Unable to create a temporary directory at '%@': error %d (%s); stack trace = %@",
                tempPath, errno, strerror(errno), NSThread.callStackSymbols);
            stopBeingRootToAccessPath(tempPath);
            exit(141);
        }

    }
    stopBeingRootToAccessPath(tempPath);

    return [tempPath retain];
}

//**************************************************************************************************************************

static NSString * managementPasswordFilePath(NSString * configName) {

    if (  configName  ) {
        NSMutableString * name = [[[configName stringByAppendingPathExtension: @"mip"] mutableCopy] autorelease];
        [name replaceOccurrencesOfString: @"/" withString: @"-S" options: 0 range: NSMakeRange(0, name.length)];
        NSString * path = [L_AS_T_MIPS stringByAppendingPathComponent: name];
        return path;
    }

    return nil;
}

//**************************************************************************************************************************

static int runAsRootWithConfigNameAndLocCodeAndManagementPasswordReturnOutput(NSString      * thePath,
                                                                              NSArray       * theArguments,
                                                                              mode_t          permissions,
                                                                              NSString      * configName,
                                                                              unsigned        configLocCode,
                                                                              NSString      * managementPassword,
                                                                              NSString     ** stdOutPtr,
                                                                              NSString     ** stdErrPtr,
                                                                              NSTimeInterval  terminationTimeout,
                                                                              NSTimeInterval  killTimeout) {

	// Runs a program as root
	//
	// If a configuration name and location code are given, set the TUNNELBLICK_CONFIG_FOLDER environment variable
	// to point to the folder containing the .ovpn configuration file
    //
    // If "stdOut" and/or "stdErr" are not nil, they are set to the output from stdout and stderr, respectively.
    // Otherwise stdout and/or stderr are both printed, with headers, to stderr.
	//
	// Returns program's termination status

    exitIfPathShouldNotBeRunAsRoot(thePath);

    exitIfPathIsNotSecure(thePath, permissions, 210);

	NSTask * task = [[[NSTask alloc] init] autorelease];

	[task setLaunchPath:thePath];
	[task setArguments:theArguments];

    int terminationStatus = 0;

    becomeRoot(@"working in runAsRootWithConfigNameAndLocCodeAndManagementPasswordReturnOutput");
    {

        if (  managementPassword.length != 0  ) {

            // Create a file with the contents of the management interface password followed by a linefeed
            // The file must be owned by root and have 0700 permissions so only root can read it.

            NSString * path = managementPasswordFilePath(configName);

            const char * path_c = [path fileSystemRepresentation];

            mode_t old_umask = umask(0077);

            FILE * file = fopen(path_c, "w");
            if (  file == NULL  ) {
                umask(old_umask);
                stopBeingRoot();
                Log(@"runAsRoot: Unable to create %@", path);
                stopBeingRoot();
                return -1;
            }

            umask(old_umask);

            const char * managementPassword_c = [[managementPassword stringByAppendingString: @""]
                                                 cStringUsingEncoding: NSASCIIStringEncoding];
            size_t len = strlen(managementPassword_c);
            size_t written = fwrite(managementPassword_c, 1, len, file);
            if (  written != len  ) {
                stopBeingRoot();
                Log(@"runAsRoot: Unable to write to %@", path);
                stopBeingRoot();
                return -1;
            }

            if (  fclose(file) != 0  ) {
                stopBeingRoot();
                Log(@"runAsRoot: Unable to close %@", path);
                stopBeingRoot();
                return -1;
            }
        }

        [task setCurrentDirectoryPath: @"/private/tmp"];

        [task setEnvironment: getSafeEnvironment(configName, configLocCode, nil)];

        NSError * error = nil;
        if (  ! [task tbLaunchAndWaitUntilDoneWithTerminationTimeout: terminationTimeout
                                                         killTimeout: killTimeout
                                                        drainTimeout: TBD_TASK_PIPE_DRAIN_SECONDS
                                                     pollingInterval: 0.1
                                                              stdOut: stdOutPtr
                                                              stdErr: stdErrPtr
                                                               error: &error]) {
            Log(@"Failed to launch '%@': %@", thePath, error);
            terminationStatus = -1;
        } else {
            terminationStatus = [task terminationStatus];
        }

        NSString * message = messageForLog(terminationStatus, stdOutPtr, stdErrPtr);
        if (  message  ) {
            Log(@"Status from %@ was %d\n%@'", thePath.lastPathComponent,  terminationStatus, message);
        }

    }
    stopBeingRoot();

    return terminationStatus;
}

//**************************************************************************************************************************

// tunnelblickd SIGTERMs this helper at 25s and SIGKILLs it at 30s. A script
// deadline has to finish before that, or the script keeps the helper's
// stdout pipe open and the daemon's drain never ends.
static int runScriptAsRootWithConfigNameAndLocCode(NSString * thePath, NSArray * theArguments, mode_t permissions, NSString * configName, unsigned configLocCode) {

    return runAsRootWithConfigNameAndLocCodeAndManagementPasswordReturnOutput(thePath, theArguments, permissions, configName, configLocCode, nil, nil, nil, 15.0, 20.0);

}

//**************************************************************************************************************************

static int runAsRoot(NSString * thePath, NSArray * theArguments, mode_t permissions) {
	return runAsRootWithConfigNameAndLocCodeAndManagementPasswordReturnOutput(thePath, theArguments, permissions, nil, 0, nil, nil, nil, 0.0, 0.0);
}

static int runScriptAsRoot(NSString * thePath, NSArray * theArguments, mode_t permissions) {
	return runAsRootWithConfigNameAndLocCodeAndManagementPasswordReturnOutput(thePath, theArguments, permissions, nil, 0, nil, nil, nil, 15.0, 20.0);
}

//**************************************************************************************************************************

static int runAsRootReturnOutput(NSString * thePath, NSArray * theArguments, mode_t permissions, NSString ** stdOut, NSString ** stdErr) {
    return runAsRootWithConfigNameAndLocCodeAndManagementPasswordReturnOutput(thePath, theArguments, permissions, nil, 0, nil, stdOut, stdErr, 0.0, 0.0);
}

//**************************************************************************************************************************

static void validateConfigName(NSString * name);
static void validateCfgLocCode(unsigned cfgLocCode);

static int runScript(NSString * scriptName, NSString * configName, unsigned   cfgLocCode) {
	// Runs one of the following scripts: connected.sh, reconnecting.sh, or post-disconnect.sh
	// Exits on error; otherwise returns the exit code from the script

    if (  ! [configName hasSuffix: @".tblk"]  ) {
        Log(@"Only a Tunnelblick VPN Configurations may run the %@ script", scriptName);
        exitOpenvpnstart(-1);
    }

    NSString * configPrefix = nil;

    switch (cfgLocCode) {
        case CFG_LOC_PRIVATE:
            Log(@"Invalid cfgLocCode (private not allowed)");
            exitOpenvpnstart(-1);
            break;

        case CFG_LOC_ALTERNATE:
			if (  gUidOfUser == 0) {
				Log(@"Invalid cfgLocCode (alternate configuration not allowed when running as root)");
				exitOpenvpnstart(-1);
			}
            configPrefix = [L_AS_T_USERS stringByAppendingPathComponent: userName()];
            break;

        case CFG_LOC_DEPLOY:
            configPrefix = gDeployPath;
            break;

        case CFG_LOC_SHARED:
            configPrefix = L_AS_T_SHARED;
            break;

        default:
            Log(@"Invalid cfgLocCode (%d)", cfgLocCode);
            exitOpenvpnstart(-1);
    }

    int returnValue = 0;

    NSString * scriptPath = [[[[configPrefix stringByAppendingPathComponent: configName]
                               stringByAppendingPathComponent: @"Contents"]
                              stringByAppendingPathComponent: @"Resources"]
                             stringByAppendingPathComponent: scriptName];

    BOOL scriptExists;

	becomeRootToAccessPath(scriptPath, @"Check if script exists");
    {

        scriptExists = [gFileMgr fileExistsAtPath: scriptPath];

    }
	stopBeingRootToAccessPath(scriptPath);

	if (  ! scriptExists  ) {
		Log(@"No such script exists: %@", scriptPath);
		return 0;
	}

    exitIfNotRootWithPermissions(scriptPath, PERMS_SECURED_ROOT_SCRIPT);

    Log(@"Executing %@ in %@...", scriptPath.lastPathComponent, [scriptPath stringByDeletingLastPathComponent]);

    returnValue = runScriptAsRoot(scriptPath, [NSArray array], PERMS_SECURED_ROOT_SCRIPT);

    Log(@"%@ returned with status %d", scriptPath.lastPathComponent, returnValue);

    return returnValue;
}

//**************************************************************************************************************************
static int runDownScript(unsigned scriptNumber, NSString * configName, unsigned cfgLocCode) {

    int returnValue = 0;

    NSString * scriptPath = [gResourcesPath stringByAppendingPathComponent:
                             (   scriptNumber == 0
                              ?  @"client.down.tunnelblick.sh"
                              : [NSString stringWithFormat: @"client.%d.down.tunnelblick.sh", scriptNumber])];

    BOOL scriptExists;

    becomeRootToAccessPath(scriptPath, @"Check if script exists");
    {

        scriptExists = [gFileMgr fileExistsAtPath: scriptPath];

    }
    stopBeingRootToAccessPath(scriptPath);

	if (  scriptExists  ) {

        exitIfNotRootWithPermissions(scriptPath, 0744);

        Log(@"Executing %@ in %@...", scriptPath.lastPathComponent, [scriptPath stringByDeletingLastPathComponent]);
        returnValue = runScriptAsRootWithConfigNameAndLocCode(scriptPath, [NSArray array], 0744, configName, cfgLocCode);
        Log(@"%@ returned with status %d", scriptPath.lastPathComponent, returnValue);
        exitOpenvpnstart(returnValue);

    }

    Log(@"Down script #%d does not exist", scriptNumber);
    exitOpenvpnstart(-1);

    return -1; // satisfy static analyizer
}

//**************************************************************************************************************************
static int runReenableNetworkServices(void) {

	int returnValue = 0;

	NSString * scriptPath = [gResourcesPath stringByAppendingPathComponent: @"re-enable-network-services.sh"];

    BOOL scriptExists;

    becomeRootToAccessPath(scriptPath, @"Check if script exists");
    {

        scriptExists = [gFileMgr fileExistsAtPath: scriptPath];

    }
    stopBeingRootToAccessPath(scriptPath);

	if (  scriptExists  ) {

		exitIfNotRootWithPermissions(scriptPath, 0744);

		Log(@"Executing %@ in %@...", scriptPath.lastPathComponent, [scriptPath stringByDeletingLastPathComponent]);
		returnValue = runScriptAsRoot(scriptPath, [NSArray array], 0744);
		Log(@"%@ returned with status %d", scriptPath.lastPathComponent, returnValue);
    	exitOpenvpnstart(returnValue);

	} else {

		Log(@"No such script exists: %@", scriptPath);
		exitOpenvpnstart(-1);
	}
	return returnValue; // Avoid analyzer warnings
}

//**************************************************************************************************************************
static int runRoutePreDownScript(BOOL kOption, BOOL kuOption, NSString * configName, unsigned cfgLocCode) {

	// Runs the route-pre-down script.
	// Includes a "-k" argument to disable network access if kOption is true and includes a "-ku" option if kuOption is true.

    int returnValue = 0;

    NSString * scriptPath = [gResourcesPath stringByAppendingPathComponent: @"client.route-pre-down.tunnelblick.sh"];

    BOOL scriptExists;

    becomeRootToAccessPath(scriptPath, @"Check if script exists");
    {

        scriptExists = [gFileMgr fileExistsAtPath: scriptPath];

    }
    stopBeingRootToAccessPath(scriptPath);

	if (  scriptExists  ) {

        exitIfNotRootWithPermissions(scriptPath, 0744);

        Log(@"Executing %@%s in %@...\n", scriptPath.lastPathComponent, (kOption ? " -k" : ""), scriptPath.stringByDeletingLastPathComponent);
		NSArray * arguments = (  kOption
							   ? (  kuOption
								  ? [NSArray arrayWithObjects: @"-k", @"-ku", nil]
								  : [NSArray arrayWithObject:  @"-k"])
							   : (  kuOption
								  ? [NSArray arrayWithObject:  @"-ku"]
								  : [NSArray array]));
        returnValue = runScriptAsRootWithConfigNameAndLocCode(scriptPath, arguments, 0744, configName, cfgLocCode);
        Log(@"%@ returned with status %d", scriptPath.lastPathComponent, returnValue);
        exitOpenvpnstart(returnValue);

    } else {

		Log(@"No such script exists: %@", scriptPath);
		exitOpenvpnstart(-1);
    }

    return returnValue; // Avoid analyzer warnings
}

//**************************************************************************************************************************
static int checkSignature(void) {

    if (  ! [gFileMgr fileExistsAtPath: TOOL_PATH_FOR_CODESIGN]  ) {  // If codesign binary doesn't exist, complain and assume it is NOT valid
        Log(@"Assuming digital signature invalid because '%@' does not exist\n", TOOL_PATH_FOR_CODESIGN);
        exitOpenvpnstart(-1);
    }

    NSString * appPath =[[gResourcesPath stringByDeletingLastPathComponent] stringByDeletingLastPathComponent]; // Remove /Contents/Resources
    NSArray * arguments = [NSArray arrayWithObjects: @"-v", appPath, nil];
    mode_t permissionsForCodesign = 0755;
    int returnValue = runAsRoot(TOOL_PATH_FOR_CODESIGN, arguments, permissionsForCodesign);
    exitOpenvpnstart(returnValue);
    return returnValue; // Avoid analyzer warnings
}

static NSString *escaped(NSString *string) {
	// Returns an escaped version of a string so it can be put after an --up or --down option in the OpenVPN command line

    if (  [string rangeOfString: @" "].length == 0  ) {
        return [NSString stringWithString: string];
    } else {
        return [NSString stringWithFormat:@"\"%@\"", string];
    }
}

static NSString * configPathFromTblkPath(NSString * path) {

	// Returns the path of the configuration file within a .tblk, or nil if there is no such configuration file

    NSString * cfgPath = [path stringByAppendingPathComponent:@"Contents/Resources/config.ovpn"];
    if (   fileExistsForRootAtPath(cfgPath)  ) {
        return cfgPath;
    }

    return nil;
}

static NSString * openvpnToUsePath (NSString * openvpnFolderPath, NSString * openvpnVersion) {
	// Returns the path to the openvpn executable to be used.
	// Arguments are the path to ...Resources/Contents/openvpn" and the name of the version to be used.
    BOOL noSuchVersion = FALSE;
    NSString * openvpnPath;
    if (   openvpnVersion
        && ( [openvpnVersion length] > 0 )
		&& ( ! [openvpnVersion isEqualToString: @"-"] )  ) {
        NSString * openvpnFolderName = [@"openvpn-" stringByAppendingString: openvpnVersion];
        openvpnPath = [[openvpnFolderPath stringByAppendingPathComponent: openvpnFolderName] // Folder with version to be used
                       stringByAppendingPathComponent: @"openvpn"];                        // openvpn binary
        BOOL isDir;
        if (   [gFileMgr fileExistsAtPath: openvpnPath isDirectory: &isDir]
            && (! isDir)  ) {
            return openvpnPath;
        }

        noSuchVersion = TRUE;
    }

    // No version specified or highest version specified or not known; find the lowest and highest versions (in NSNumericSearch order)
    NSString * lowestDirSoFar = nil;
    NSString * highestDirSoFar = nil;
    NSString * dir;
    NSDirectoryEnumerator * dirEnum = [gFileMgr enumeratorAtPath: openvpnFolderPath];
    while (  (dir = [dirEnum nextObject])  ) {
        [dirEnum skipDescendents];
        if (  [dir hasPrefix: @"openvpn-"]  ) {
            if (   ( ! lowestDirSoFar )
                || ( [dir compare: lowestDirSoFar options: NSNumericSearch] == NSOrderedAscending )  ) {
                lowestDirSoFar = dir;
            }
            if (   ( ! highestDirSoFar )
                || ( [dir compare: highestDirSoFar options: NSNumericSearch] == NSOrderedDescending )  ) {
                highestDirSoFar = dir;
            }
        }
    }

    if (  ! lowestDirSoFar  ) {
        Log(@"%@ does not have any versions of OpenVPN", openvpnFolderPath);
        exitOpenvpnstart(-1);
    }

	NSString * dirToUse = ([openvpnVersion isEqualToString: @"-"]
						   ? highestDirSoFar
						   : lowestDirSoFar);

    if (  noSuchVersion  ) {
        Log(@"OpenVPN version '%@' is not included in this copy of Tunnelblick, using version %@.",
                openvpnVersion,
                [lowestDirSoFar substringFromIndex: @"openvpn-".length]);
    }

    openvpnPath = [[openvpnFolderPath stringByAppendingPathComponent: dirToUse] // Folder with version to be used
                   stringByAppendingPathComponent: @"openvpn"];                        // openvpn binary

    return openvpnPath;
}

//**************************************************************************************************************************
static int getProcesses(struct kinfo_proc** procs, unsigned * number) {
	//Fills in process information

	int					mib[4]	= { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    struct	kinfo_proc* info;
	size_t				length;
    unsigned			level	= 3;

    if (sysctl(mib, level, NULL, &length, NULL, 0) < 0) return -1;
    if (!(info = malloc(length))) return -1;
    if (sysctl(mib, level, info, &length, NULL, 0) < 0) {
        free(info);
        return -1;
    }

	*procs = info;
	*number = length / sizeof(struct kinfo_proc);
    return 0;
}

static void killOneOpenvpn(pid_t pid) {

	// Sends SIGTERM to the specified openvpn process, or complains and exits with an error

    if (  ! ALLOW_OPENVPNSTART_KILL  ) {
        Log(@"The kill command is not allowed");
        exitOpenvpnstart(-1);
    }

    unsigned count = 0;
    struct kinfo_proc * info = NULL;

    if (  getProcesses(&info, &count) == 0 ) {
        unsigned i;
        for (  i = 0; i < count; i++  ) {

            pid_t process_pid  = info[i].kp_proc.p_pid;
            if (  pid == process_pid  ) {

                char* process_name = info[i].kp_proc.p_comm;
                if (  strcmp(process_name, "openvpn") == 0  ) {

                    free(info);

                    BOOL didKill;

                    becomeRoot(@"kill one specified OpenVPN process");
                    {

                        didKill = (  kill(pid, SIGTERM) == 0  );

                    }
                    stopBeingRoot();

                    if (  didKill  ) {
                        return;
                    }

                    if (  errno == ESRCH  ) {
                        Log(@"killOneOpenvpn(%lu): kill() failed: Process does not exist", (unsigned long) pid);
                        exitOpenvpnstart(OPENVPNSTART_NO_SUCH_OPENVPN_PROCESS);
						return; // Make analyzer happy
                    }

                    Log(@"killOneOpenvpn(%lu): kill() failed; errno %d: %s", (unsigned long) pid, errno, strerror(errno));
                    exitOpenvpnstart(-1);
					return; // Make analyzer happy
                }
            }
        }

        free(info);

        Log(@"killOneOpenvpn(%lu): Process does not exist", (unsigned long) pid);
        exitOpenvpnstart(OPENVPNSTART_NO_SUCH_OPENVPN_PROCESS);
    } else {
        Log(@"killOneOpenvpn(%lu): Unable to get process information via getProcesses()", (unsigned long) pid);
        exitOpenvpnstart(-1);
    }
}

static void killAllOpenvpn(void) {
	//Kills all processes named 'openvpn'

    if (  ! ALLOW_OPENVPNSTART_KILLALL  ) {
        Log(@"The killall command is no longer allowed");
        exitOpenvpnstart(-1);
    }

    NSArray  * arguments = [NSArray arrayWithObject: @"openvpn"];
    runAsRoot(TOOL_PATH_FOR_KILLALL, arguments, 0755);
}

//**************************************************************************************************************************
static NSString * constructLogBase(NSString * configurationFile, unsigned cfgLocCode) {
    // Get a "standardized" path to the configuration file to construct the name of the log file
    // This standardized path is used only for constructing the name of the log file, and is NOT used as a path to get to anything.
    //
    // We use this standardized path to construct the name because scripts have access to the username, but don't have access to the
    // actual location of the home folder, and the home folder may be located in a non-standard location (on a remote volume for example).
    // So scripts can construct the name of the log file, and from that, the path to the log file, using only the username.
    //
    // For shadow copies or private configurations, the path is constructed from a "standardized" path to the private config file:
    //      /Users/_USERNAME_/Library/Application Support/Tunnelblick/Configurations/Folder/Subfolder/config.ovpn
    //
    // If the configuration file is a .tblk, the path to the actual configuration file inside it is used.

    NSString * configPrefix = nil;
    switch (cfgLocCode) {
        case CFG_LOC_PRIVATE:
        case CFG_LOC_ALTERNATE:
			if (  gUidOfUser == 0  ) {
				Log(@"Invalid cfgLocCode (private or alternate configuration  but no user ID is available)");
				exitOpenvpnstart(-1);
			}
			// THIS IS NOT USED AS A PATHNAME. SEE NOTE ABOVE.
            configPrefix = [NSString stringWithFormat: @"/Users/%@/Library/Application Support/Tunnelblick/Configurations", userName()];
            break;
        case CFG_LOC_DEPLOY:
            configPrefix = gDeployPath;
            break;
        case CFG_LOC_SHARED:
            configPrefix = L_AS_T_SHARED;
            break;
        default:
            Log(@"Invalid cfgLocCode = %u", cfgLocCode);
            exitOpenvpnstart(-1);
    }

    NSMutableString * base = [[[configPrefix stringByAppendingPathComponent: configurationFile] mutableCopy] autorelease];
    if (  [[base pathExtension] isEqualToString: @"tblk"]  ) {
        [base appendString: @"/Contents/Resources/config.ovpn"];
    }

    [base replaceOccurrencesOfString: @"-" withString: @"--" options: 0 range: NSMakeRange(0, [base length])];
    [base replaceOccurrencesOfString: @"/" withString: @"-S" options: 0 range: NSMakeRange(0, [base length])];

    return [NSString stringWithString: base];
}

static NSString * constructOpenVPNLogPath(NSString * configurationFile, unsigned cfgLocCode, NSString * openvpnstartArgString, unsigned port) {
	// Returns a path for an OpenVPN log file.
	// It is composed of a prefix, the configuration path with "-" replaced by "--" and "/" replaced by "-S", and extensions of
	//      * an underscore-separated list of the values for useScripts, skipScrSec, cfgLocCode, noMonitor, and bitMask
	//      * the port number; and
	//      * "log"
	//
	// If the configuration file is in the home folder, we pretend it is in /Users/username instead (just for the purpose
	// of creating the filename -- we never try to access /Users/username...). We do this because
	// the scripts have access to the username, but don't have access to the actual location of the home folder, and the home
	// folder may be located in a non-standard location (on a remote volume for example).

    NSString * logBase = constructLogBase(configurationFile, cfgLocCode);
    NSString * returnVal = [NSString stringWithFormat: @"%@/%@.%@.%d.openvpn.log", L_AS_T_LOGS, logBase, openvpnstartArgString, port];
    return returnVal;
}

static NSString * constructScriptLogPath(NSString * configurationFile, unsigned cfgLocCode) {
	// Returns a path for a script log file.
	// It is composed of a prefix, the configuration path with "-" replaced by "--" and "/" replaced by "-S", and an extension of "log"
	//
	// If the configuration file is in the home folder, we pretend it is in /Users/username instead (just for the purpose
	// of creating the filename -- we never try to access /Users/username...). We do this because
	// the scripts have access to the username, but don't have access to the actual location of the home folder, and the home
	// folder may be located in a non-standard location (on a remote volume for example).
	// It is composed of a prefix, the configuration path with "-" replaced by "--" and "/" replaced by "-S", and an extensions of "script.log"

    NSString * logBase = constructLogBase(configurationFile, cfgLocCode);
    NSString * returnVal = [NSString stringWithFormat: @"%@/%@.script.log", L_AS_T_LOGS, logBase];
    return returnVal;
}

static NSString * createOpenVPNLog(NSString* configurationFile, unsigned cfgLocCode, unsigned port) {
	// Sets up the OpenVPN log file. The filename itself encodes the configuration file path, openvpnstart arguments, and port info.
	// The log file is owned by root and gives root read/write access and everyone read access. That works because when OpenVPN
    // is started, it runs as root, opens the file and truncates it, and keeps it open for writing. By truncating the file, OpenVPN
    // preserves its ownership and permissions. If OpenVPN later runs as user "nobody", it can still write to the file because
    // it opened the file while running as root.

    NSString * logPath = constructOpenVPNLogPath(configurationFile, cfgLocCode, gStartArgs, port);
    NSDictionary * logAttributes = [NSDictionary dictionaryWithObject: [NSNumber numberWithUnsignedLong: 0644] forKey: NSFilePosixPermissions];

    BOOL created;

    becomeRoot(@"create OpenVPN log file");
    {

        created = [gFileMgr createFileAtPath: logPath contents: [NSData data] attributes: logAttributes];

    }
    stopBeingRoot();

    if (  ! created  ) {
        Log(@"Warning: Failed to create OpenVPN log file at %@ with attributes %@", logPath, logAttributes);
        exitOpenvpnstart(-1);
    }

    return logPath;
}

static NSString * createScriptLog(NSString* configurationFile, unsigned cfgLocCode) {
	// Sets up a new script log file. The filename itself encodes the configuration file path.
	// The log file is created with permissions allowing everyone read access and an ACL to allow
    // everyone to append.

    NSString * logPath = constructScriptLogPath(configurationFile, cfgLocCode);
    NSDictionary * logAttributes = [NSDictionary dictionaryWithObject: [NSNumber numberWithUnsignedLong: 0644] forKey: NSFilePosixPermissions];

    NSString * dateCmdLine = [NSString stringWithFormat:@"%@ %@openvpnstart starting OpenVPN\n",
							  [[NSDate date] openvpnMachineReadableLogRepresentation], TB_LOG_PREFIX];
    const char * bytes = [dateCmdLine UTF8String];
    NSData * dateCmdLineAsData = [NSData dataWithBytes: bytes length: strlen(bytes)];

    BOOL created;

    becomeRoot(@"create script log file");
    {

        created = [gFileMgr createFileAtPath: logPath contents: dateCmdLineAsData attributes: logAttributes];
        if (  created  ) {
            // "everyone" is a special identifier denoting any user, not a user named "everyone"
            NSArray * arguments = @[@"+a#",
                                    @"1",
                                    @"everyone allow append",
                                    logPath];
            OSStatus status = runTool(TOOL_PATH_FOR_CHMOD, arguments, nil, nil);
            if (  status != 0  ) {
                stopBeingRoot();
                Log(@"Could not set ACL on file");
                exitOpenvpnstart(-1); // Error already logged
            }
        }

    }
    stopBeingRoot();

    if (  ! created  ) {
        Log(@"Failed to create scripts log file at %@ with attributes %@", logPath, logAttributes);
    }

    return logPath;
}

static void deleteAllLogFiles(void) {

	// Deletes all log files associated with OpenVPN log files that have the OPENVPNSTART_NOT_WHEN_COMPUTER_STARTS bit set in the bitmask encoded in their filenames.
    // Also deletes all log files that have a "last modified" date earlier than one week ago

	// Make a list of filename prefixes for files that can be deleted
	NSMutableArray * prefixes = [NSMutableArray arrayWithCapacity: 10];
    NSString * filename;
    NSDirectoryEnumerator * dirEnum = [gFileMgr enumeratorAtPath: L_AS_T_LOGS];
    while (  (filename = [dirEnum nextObject])  ) {
        [dirEnum skipDescendents];

        // Add OpenVPN log files that have the "OPENVPNSTART_NOT_WHEN_COMPUTER_STARTS" bit set
		if (  [filename hasSuffix: @".openvpn.log"]  ) {
			NSString * withStartArgs = [[[filename stringByDeletingPathExtension]   // Remove .log
										 stringByDeletingPathExtension]				// Remove .openvpn
										stringByDeletingPathExtension];				// Remove port
			NSString * startArgsString = [withStartArgs pathExtension];
			NSArray * startArgs = [startArgsString componentsSeparatedByString: @"_"];
			if (  [startArgs count] != OPENVPNSTART_LOGNAME_ARG_COUNT  ) {
				Log(@"Expected %lu encoded start arguments but found %lu in '%@' for OpenVPN log file %@",
						(unsigned long)[startArgs count], (unsigned long)OPENVPNSTART_LOGNAME_ARG_COUNT, startArgsString, filename);
				exitOpenvpnstart(-1);
			}
			unsigned bitMask = (unsigned)[[startArgs objectAtIndex: OPENVPNSTART_LOGNAME_ARG_BITMASK_IX] intValue];
			if (  0 != (bitMask & OPENVPNSTART_NOT_WHEN_COMPUTER_STARTS)  ) {
				NSString * prefix = [withStartArgs stringByDeletingPathExtension];    // Remove openvpnstartArgs
				[prefixes addObject: prefix];
			}
		}

        // Add any file that has not been modified in the last week
        NSString * fullPath = [L_AS_T_LOGS stringByAppendingPathComponent: filename];
        NSDictionary * dict = [gFileMgr tbFileAttributesAtPath: fullPath traverseLink: NO];
        NSDate * modificationDate = [dict fileModificationDate];
        NSDate * oneWeekAgo = [NSDate dateWithTimeIntervalSinceNow: -7.0 * 24.0 * 60.0 * 60.0 ];
        NSComparisonResult result = [modificationDate compare: oneWeekAgo];
        if (  result == NSOrderedAscending  ) {
            [prefixes addObject: filename];
        }
	}

	// Delete all files that have one of those prefixes
	dirEnum = [gFileMgr enumeratorAtPath: L_AS_T_LOGS];
    while (  (filename = [dirEnum nextObject])  ) {
		[dirEnum skipDescendents];

		// If filename is prefixed by one of the basenames, delete the file
		NSString * prefix;
		NSEnumerator * e = [prefixes objectEnumerator];
		while (  (prefix = [e nextObject])  ) {
			if (  [filename hasPrefix: prefix]  ) {
				NSString * fullPath = [L_AS_T_LOGS stringByAppendingPathComponent: filename];

                BOOL ok;

                becomeRoot(@"delete a log file");
                {

                    ok = [gFileMgr tbRemoveFileAtPath: fullPath handler: nil];

                }
				stopBeingRoot();

                if (  ! ok  ) {
					Log(@"Error occurred trying to delete log file %@", fullPath);
				}
				continue;
			}
		}
	}
}

static void deleteLogFiles(NSString * configurationFile, unsigned cfgLocCode) {
	// Deletes OpenVPN log files and script log files associated with a specified configuration file and location code

	becomeRoot(@"delete log files");
    {

        // Delete ALL log files for the specified configuration file and location code
        NSString * logPath = constructScriptLogPath(configurationFile, cfgLocCode);
        NSString * logPathPrefix = [[logPath stringByDeletingPathExtension] stringByDeletingPathExtension];     // Remove .script.log

        NSString * filename;
        NSDirectoryEnumerator * dirEnum = [gFileMgr enumeratorAtPath: L_AS_T_LOGS];
        while (  (filename = [dirEnum nextObject])  ) {
            [dirEnum skipDescendents];
            if (  [[filename pathExtension] isEqualToString: @"log"]  ) {
                NSString * oldFullPath = [L_AS_T_LOGS stringByAppendingPathComponent: filename];
                if (  [oldFullPath hasPrefix: logPathPrefix]  ) {
                    if (  ! [gFileMgr tbRemoveFileAtPath:oldFullPath handler: nil]  ) {
                        Log(@"Error occurred trying to delete log file %@", oldFullPath );
                    }
                }
            }
        }

    }
    stopBeingRoot();
}

static void expectDisconnect(unsigned int flag, NSString * filename) {

	NSString * path = [L_AS_T_EXPECT_DISCONNECT_FOLDER_PATH stringByAppendingPathComponent: filename];

    becomeRoot([NSString stringWithFormat: @"Create or delete %@", path]);
    {

        if (  flag == 0  ) {
            [gFileMgr tbRemovePathIfItExists: path];
        } else if (  flag == 1  ) {
            if (  ! [gFileMgr fileExistsAtPath: path]  ) {
                [gFileMgr createFileAtPath: path contents: nil attributes: nil];
            }
        } else {
            Log(@"expectDisconnect: flag is not 0 or 1, it is %u", flag);
            exitOpenvpnstart(-1);
        }

    }
    stopBeingRoot();
}

static void shuttingDownComputer (void) {

	NSString * path = @"/Library/Application Support/Tunnelblick/shutting-down-computer.txt";

	if (  [gFileMgr fileExistsAtPath: path]  ) {
		Log(@"createShuttingDownFlagFile: Flag file already exists");
		return;
	}

    BOOL ok;

    becomeRoot(@"To create shutdown flag file");
    {

        ok = [gFileMgr createFileAtPath: path contents: nil attributes: nil] ;

    }
    stopBeingRoot();

	if (  ok ) {
		Log(@"createShuttingDownFlagFile: Created flag file");
	} else {
		Log(@"createShuttingDownFlagFile: Could not create flag file");
	}

	expectDisconnect(1, @"ALL");
}

static void printTunnelblickKextPolicy(void) {

    if (  ! [gFileMgr fileExistsAtPath: TOOL_PATH_FOR_SQLITE3]) {
        Log(@"'sqlite3 not found at %@", TOOL_PATH_FOR_SQLITE3);
        exitOpenvpnstart(-1);
    }

    NSArray * arguments = @[@"-separator", @"|",
							@"-list",
							@"/private/var/db/SystemPolicyConfiguration/KextPolicy",
							@"select bundle_id, team_id, developer_name, allowed, flags from kext_policy where bundle_id like 'net.tunnelblick.%' ;"];
    NSString * stdOut = @"";
    NSString * stdErr = @"";
    int status = runAsRootReturnOutput(TOOL_PATH_FOR_SQLITE3, arguments, 0755, &stdOut, &stdErr);

	Log(@"%@", stdOut);
	Log(@"%@", stdErr);

    if (  status != 0  ) {
		Log(@"/usr/bin/sqlite3 returned error %d", status);
		exitOpenvpnstart(-1);
	}
}

//**************************************************************************************************************************

static void compareShadowCopy (NSString * displayName) {
	// Compares the specified private configuration .tblk with its shadow copy.
	// Returns the results as one of the following result codes:
    //      OPENVPNSTART_COMPARE_CONFIG_SAME
    //      OPENVPNSTART_COMPARE_CONFIG_DIFFERENT

	if (  gUidOfUser == 0  ) {
		Log(@"Invalid cfgLocCode (compareShadowCopy not allowed when running as root)");
		exitOpenvpnstart(-1);
	}

    NSString * privatePrefix = [userHome() stringByAppendingPathComponent:@"/Library/Application Support/Tunnelblick/Configurations"];
    NSString * shadowPrefix  = [L_AS_T_USERS stringByAppendingPathComponent: userName()];

    NSString * privatePath = [[privatePrefix stringByAppendingPathComponent: displayName] stringByAppendingPathExtension: @"tblk"];
    NSString * shadowPath  = [[shadowPrefix  stringByAppendingPathComponent: displayName] stringByAppendingPathExtension: @"tblk"];

    if (  folderExistsForRootAtPath(privatePath)  ) {
        if (  folderExistsForRootAtPath(shadowPath)  ) {
            BOOL areEqual;
            becomeRoot(@"check if config contents are equal");
            {

                areEqual = [gFileMgr contentsEqualAtPath: privatePath andPath: shadowPath];

            }
            stopBeingRoot();

            if (  areEqual  ) {
                exitOpenvpnstart(OPENVPNSTART_COMPARE_CONFIG_SAME);
            }
		} else {
			Log(@"Shadow configuration does not exist: %@", shadowPath);
		}
	} else {
		Log(@"Private configuration does not exist: %@", privatePath);
	}

	exitOpenvpnstart(OPENVPNSTART_COMPARE_CONFIG_DIFFERENT);
}

static BOOL revertToShadowWorker (NSString * displayName) {

    // Reverts the specified private configuration .tblk to its shadow copy.
    //
    // fileName is the display name of the configuration, plus the .tblk extension
    //
    // To do this safely:
    //
    // AS ROOT:
    //
    //    1. Make an only-root-writable copy of the shadow configuration in L_AS_T/<UUID>
    //
    //    2. Set all permissions of the copy as if it were owned by the user
    //
    //    3. Force move the copy to the user's Configurations folder, or to the appropriate subfolder of that folder
    //
    //    4. Set ownership of the copy to the user and user's group

    if (  gUidOfUser == 0  ) {
        Log(@"Revert to secure configuration is not allowed when running as root");
        return NO;
    }

    NSString * fileName = [displayName stringByAppendingPathExtension: @"tblk"];

    NSString * shadowPrefix  = [L_AS_T_USERS stringByAppendingPathComponent: userName()];
    NSString * shadowPath    = [shadowPrefix stringByAppendingPathComponent: fileName];

    if (   ! folderExistsForRootAtPath(shadowPath)  ) {
        Log(@"No secured (shadow) copy of a .tblk at %@", shadowPath);
        return NO;
    }

    NSString * privatePrefix = [userHome()    stringByAppendingPathComponent: @"Library/Application Support/Tunnelblick/Configurations"];
    NSString * privatePath   = [privatePrefix stringByAppendingPathComponent: fileName];

    NSString * tempCopyPath  = [L_AS_T_TEMP stringByAppendingPathComponent: NSUUID.UUID.UUIDString];

    becomeRoot(@"revert to use shadow configuration");
    {

        // Make a temporary copy
        BOOL result = [gFileMgr tbCopyPath: shadowPath toPath: tempCopyPath handler: nil];
        if (  ! result  ) {
            stopBeingRoot();
            return NO;
        }

        // Set ownership and permissions on the temporary copy as if it were the user's copy
        result = secureOneFolderMaintainOwnership(tempCopyPath, YES, gUidOfUser, NO);
        if (  ! result  ) {
            [gFileMgr tbRemovePathIfItExists: tempCopyPath];
            stopBeingRoot();
            return NO;
        }

        // If this is revert from a safe install, the user's private path won't exist.
        // It needs to exist so we can do the renamex_np swap, so create it as an empty folder.
        if (  ! [gFileMgr fileExistsAtPath: privatePath]  ) {
            NSDictionary * attributes = @{NSFileOwnerAccountID      : @0,
                                          NSFileGroupOwnerAccountID : @0,
                                          NSFilePosixPermissions    : @0600};
            NSError * err = nil;
            if (  ! [gFileMgr createDirectoryAtPath: privatePath
                        withIntermediateDirectories: YES
                                         attributes: attributes
                                              error: &err]  ) {
                Log(@"createFileAtPath: error creating directory '%@'; error was %@", privatePath, err);
                exitOpenvpnstart(-1);
            }
        }

        // Swap the temporary copy and the user's private copy
        errno = 0;
        int status = renamex_np(tempCopyPath.fileSystemRepresentation,
                                privatePath.fileSystemRepresentation,
                                RENAME_SWAP | RENAME_NOFOLLOW_ANY);
        if (  status != 0  ) {
            Log(@"Error from renamex_np(): errno = %d ('%s')\nfrom %@\nto   %@", errno, strerror(errno), tempCopyPath,privatePath);
            [gFileMgr tbRemovePathIfItExists: tempCopyPath];
            stopBeingRoot();
            return NO;
        }

        // Remove the user's original private copy or the empty one we created to do the renamex_np (which was swapped to be in L_AS_T_TEMP)
        NSError * err = nil;
        if (  ! [gFileMgr removeItemAtPath: tempCopyPath error: &err]  ) {
            Log(@"revertToShadowWorker: Error deleting temporary file: %@", err);
            stopBeingRoot();
            return NO;
        }
        
    }
    stopBeingRoot();

    Log(@"Created or replaced %@ from %@", privatePath, shadowPath);
    return YES;
}

static void revertToShadow (NSString * fileName) {
    // Reverts the specified private configuration .tblk to its shadow copy.
    //
    // fileName is the display name of the configuration, plus the .tblk extension

    BOOL ok = revertToShadowWorker(fileName);

    exitOpenvpnstart(  ok
                     ? OPENVPNSTART_REVERT_CONFIG_OK
                     : OPENVPNSTART_REVERT_ERROR);
}

static void printSanitizedConfigurationFile(NSString * configFile, unsigned cfgLocCode) {

    BOOL needRoot = FALSE;
    NSString * configPrefix = nil;
    switch (cfgLocCode) {
        case CFG_LOC_PRIVATE:
        case CFG_LOC_ALTERNATE:
			if (  gUidOfUser == 0  ) {
				Log(@"Invalid cfgLocCode (printSanitizedConfigurationFile on a private or alternate configuration not allowed when running as root)");
				exitOpenvpnstart(-1);
			}

            configPrefix = [[[[userHome() stringByAppendingPathComponent: @"Library"]
                              stringByAppendingPathComponent: @"Application Support"]
                             stringByAppendingPathComponent: @"Tunnelblick"]
                            stringByAppendingPathComponent: @"Configurations"];
            break;
        case CFG_LOC_DEPLOY:
            configPrefix = gDeployPath;
            needRoot = TRUE;
            break;
        case CFG_LOC_SHARED:
            configPrefix = L_AS_T_SHARED;
            needRoot = TRUE;
            break;
        default:
            Log(@"Invalid cfgLocCode = %u", cfgLocCode);
            exitOpenvpnstart(-1);
    }

    NSString * configSuffix = @"";
    if (  [[configFile pathExtension] isEqualToString: @"tblk"]  ) {
        configSuffix = @"Contents/Resources/config.ovpn";
    }

    NSString * actualConfigPath = [[configPrefix
                                    stringByAppendingPathComponent: configFile]
                                   stringByAppendingPathComponent: configSuffix];

    NSData * data;

    if (  needRoot ) {
        becomeRootToAccessPath(actualConfigPath, @"get config contents");
        {

            data = [gFileMgr contentsAtPath: actualConfigPath];

        }
        stopBeingRoot();
    } else {

        data = [gFileMgr contentsAtPath: actualConfigPath];
    }

    if (  ! data  ) {
        Log(@"Cannot read configuration file at %@", actualConfigPath);
        exitOpenvpnstart(-1);
    }

    NSString * cfgContents = [[[NSString alloc] initWithData: data encoding: NSUTF8StringEncoding] autorelease];
	if (  ! cfgContents  ) {
		Log(@"Could not interpret the configuration file at %@ as UTF-8", actualConfigPath);
		exitOpenvpnstart(-1);
	}

    NSString * sanitizedCfgContents = sanitizedConfigurationContents(cfgContents);
    if (  ! sanitizedCfgContents  ) {
        Log(@"There was a problem in the configuration file at %@", actualConfigPath);
        exitOpenvpnstart(-1);
    }

    Log(@"%@", sanitizedCfgContents);
    exitOpenvpnstart(EXIT_SUCCESS);
}

//**************************************************************************************************************************

static void loadOneKext(NSString * tunOrTap) {

    NSString * path =[NSString stringWithFormat: @"/Library/Extensions/tunnelblick-%@.kext",tunOrTap];

    NSURL * url = [NSURL fileURLWithPath: path];
    if (  ! url  ) {
        Log(@"Could not create file URL from '%@'", path);
        exitOpenvpnstart(OPENVPNSTART_COULD_NOT_LOAD_KEXT);
    }

    // Loading kexts sometimes fails temporarily, so we try up to five times, waiting one second between tries
    unsigned i;
    for (i=0; i < 5; i++) {
        OSReturn status;

        becomeRoot(@"Load a kext");
        {

            status = KextManagerLoadKextWithURL((CFURLRef)url, (CFArrayRef)@[]);

        }
        stopBeingRoot();

        if (  status == kOSReturnSuccess  ) {
            Log(@"The system reported that the %@ kext was loaded successfully", tunOrTap);
            break;
        }

        Log(@"Failed to load the %@ kext; status = %d", tunOrTap, status);
        sleep(1);
    }

    unsigned mask;

    becomeRoot(@"to run getLoadedKextsMask()");
    {

        mask = getLoadedKextsMask();

    }
    stopBeingRoot();

    BOOL actuallyLoaded = (  [tunOrTap isEqualToString: @"tap"]
                           ? (0 != (mask & OPENVPNSTART_OUR_TAP_KEXT))
                           : (0 != (mask & OPENVPNSTART_OUR_TUN_KEXT)));
    if (  actuallyLoaded  ) {
        return;
    }

    Log(@"Unable to load net.tunnelblick.tun and/or net.tunnelblick.tap kexts in 5 tries."
        @" (It was not loaded even though the system said it was loaded.)");
    exitOpenvpnstart(OPENVPNSTART_COULD_NOT_LOAD_KEXT);
}

static void loadKexts(unsigned int bitMask) {

	//Tries to load kexts. May complain and exit if can't become root or if can't load kexts

    if (  (bitMask & OPENVPNSTART_OUR_TAP_KEXT) != 0  ) {
        loadOneKext(@"tap");
    }

    if (  (bitMask & OPENVPNSTART_OUR_TUN_KEXT) != 0  ) {
        loadOneKext(@"tun");
    }
}

static NSString * kOSKextReturnStringFromCode(int code) {

	NSDictionary * dict = @{
							@kOSKextReturnInternalError:	@"kOSKextReturnInternalError",
							@kOSKextReturnNoMemory:			@"kOSKextReturnNoMemory",
							@kOSKextReturnNoResources:		@"kOSKextReturnNoResources",
							@kOSKextReturnNotPrivileged:	@"kOSKextReturnNotPrivileged",
							@kOSKextReturnInvalidArgument:	@"kOSKextReturnInvalidArgument",
							@kOSKextReturnNotFound:			@"kOSKextReturnNotFound",
							@kOSKextReturnBadData:			@"kOSKextReturnBadData",
							@kOSKextReturnSerialization:	@"kOSKextReturnSerialization",
							@kOSKextReturnUnsupported:		@"kOSKextReturnUnsupported",
							@kOSKextReturnDisabled:			@"kOSKextReturnDisabled",
							@kOSKextReturnNotAKext:			@"kOSKextReturnNotAKext",
							@kOSKextReturnValidation:		@"kOSKextReturnValidation",
							@kOSKextReturnAuthentication:	@"kOSKextReturnAuthentication",
							@kOSKextReturnDependencies:		@"kOSKextReturnDependencies",
							@kOSKextReturnArchNotFound:		@"kOSKextReturnArchNotFound",
							@kOSKextReturnCache:			@"kOSKextReturnCache",
							@kOSKextReturnDeferred:			@"kOSKextReturnDeferred",
							@kOSKextReturnBootLevel:		@"kOSKextReturnBootLevel",
							@kOSKextReturnNotLoadable:		@"kOSKextReturnNotLoadable",
							@kOSKextReturnLoadedVersionDiffers: @"kOSKextReturnLoadedVersionDiffers",
							@kOSKextReturnDependencyLoadError: @"kOSKextReturnDependencyLoadError",
							@kOSKextReturnLinkError:		@"kOSKextReturnLinkError",
							@kOSKextReturnStartStopError:	@"kOSKextReturnStartStopError",
							@kOSKextReturnInUse:			@"kOSKextReturnInUse",
							@kOSKextReturnTimeout:			@"kOSKextReturnTimeout",
							@kOSKextReturnStopping:			@"kOSKextReturnStopping",
#if 0
							// The following are not defined in the 10.11 SDK used by Xcode 7.3.1 and are probably not needed
							@kOSKextReturnSystemPolicy:		@"kOSKextReturnSystemPolicy",
							@kOSKextReturnKCLoadFailure:	@"kOSKextReturnKCLoadFailure",
							@kOSKextReturnKCLoadFailureSystemKC: @"kOSKextReturnKCLoadFailureSystemKC",
							@kOSKextReturnKCLoadFailureAuxKC:	@kOSKextReturnKCLoadFailureAuxKC"
#endif
						   };

	NSString * result = [dict objectForKey: [NSNumber numberWithInt: code]];
	if (  ! result  ) {
		result = @"<error not known by Tunnelblick>";
	}

	return result;
}

static void unloadOneKext(NSString * bundleIdentifier) {

	NSArray * arguments = @[@"-b", bundleIdentifier];
	OSStatus status = runAsRoot(TOOL_PATH_FOR_KEXTUNLOAD, arguments, 0755);
	if (  status == EXIT_SUCCESS  ) {
        Log(@"Successfully unloaded kext '%@'", bundleIdentifier);
    } else {
        Log(@"Could not unload kext '%@'; error %d (%@)", bundleIdentifier, status, kOSKextReturnStringFromCode(status));
    }
}

static void unloadKexts(unsigned int bitMask) {

	// Tries to UNload kexts. Ignores errors because this is a non-critical function, and the unloading fails if a kext is in use

    if (  (bitMask & OPENVPNSTART_OUR_TAP_KEXT) != 0  ) {
        unloadOneKext(@"net.tunnelblick.tap");
        unloadOneKext(@"foo.tap");
    }

    if (  (bitMask & OPENVPNSTART_OUR_TUN_KEXT) != 0  ) {
        unloadOneKext(@"net.tunnelblick.tun");
        unloadOneKext(@"foo.tun");
    }
}

static BOOL forceCopyFileAsRoot(NSString * sourceFullPath, NSString * targetFullPath) {

    // Assume copying something in .tblk/Contents/Resources, but handle something in .tblk/Contents
    NSString * resourcesFolder = [targetFullPath  stringByDeletingLastPathComponent];
    if (  [[resourcesFolder lastPathComponent] isNotEqualTo: @"Resources"]  ) {
        if (  [[resourcesFolder lastPathComponent] isNotEqualTo: @"Contents"]) {
            Log(@"Copying from/to unknown folder: %@", targetFullPath);
            return FALSE;
        }

        resourcesFolder = [resourcesFolder stringByAppendingPathComponent: @"Resources"];
    }

    BOOL ok;

    becomeRoot(@"Install or replace safe file in configuration");
    {

        // Create the .tblk folder structure if it does not exist already
        if ( ! [gFileMgr fileExistsAtPath: resourcesFolder]  ) {
            NSDictionary * attributes = @{NSFileOwnerAccountID :      @0,
                                          NSFileGroupOwnerAccountID : @0,
                                          NSFilePosixPermissions :    [NSNumber numberWithInt: PERMS_SECURED_FOLDER]
            };
            if (  ! [gFileMgr tbCreateDirectoryAtPath: resourcesFolder withIntermediateDirectories: YES attributes: attributes]  ) {
                stopBeingRoot();
                return FALSE;
            }
        }

        if (  ! [gFileMgr tbRemovePathIfItExists: targetFullPath]  ) {
            stopBeingRoot();
            return FALSE;
        }

        ok = [gFileMgr tbCopyPath: sourceFullPath toPath: targetFullPath handler: nil];

    }
    stopBeingRoot();

    if (  ok ) {
        Log(@"Copied %@ into %@",
                targetFullPath.lastPathComponent, targetFullPath.stringByDeletingLastPathComponent);
    }

    return ok;
}

static BOOL isSafeConfigFileForInstallOrUpdate(NSString * sourcePath) {

    BOOL ok = TRUE;
    becomeRoot(@"isSafeConfigFileForInstallOrUpdate");
    {
        ConfigurationParser * parser = [ConfigurationParser parsedConfigurationAtPath: sourcePath];
        if ( ! parser  ) {
            NSLog(@"Could not create a ConfigurationParser for %@", sourcePath);
            ok = FALSE;
        }

        ok = [parser doesNotContainAnyUnsafeOptions] && ok;
    }
    stopBeingRoot();

    return ok;
}

//**************************************************************************************************************************

static BOOL safeUpdateWorker(NSString * sourcePath, NSString * targetPath, BOOL doUpdate) {

    // sourcePath must be a secure (in L_AS_T_TEMP) copy of the user's safe configuration.
    // targetPath must be the path of the shadow configuration that is to be updated.
    //
    // Installs a "safe" configuration or replaces a configuration with a "safe" one, or tests that such an install or replacement can be done.
    // A "safe" configuration can contain only certificate and key files and/or Info.plist and/or a config.ovpn which does not have
    // options that invoke scripts and/or files that are identical to files in the existing configuration.
    //
    // "Safe" installs/replacements can only be done to a private configuration (source in L_AS_T_TEMP, target = secured shadow copy).
    //
    // *** MUST BE CALLED AS ROOT ***

    errorExitIfDotDotOrSymlinkInPath(sourcePath);
    errorExitIfDotDotOrSymlinkInPath(targetPath);

    NSString * sourceTblkName = sourcePath.lastPathComponent;

    if (  [sourceTblkName isNotEqualTo: targetPath.lastPathComponent]  ) {
        Log(@"Names do not match: source at %@ and target at %@", sourcePath, targetPath);
        exitOpenvpnstart(-1);
    }

    NSString * shadowPrefix = [L_AS_T_USERS stringByAppendingPathComponent: userName()];

    if (  ! (   [sourcePath hasPrefix: [L_AS_T_TEMP  stringByAppendingString: @"/"]]
             && [targetPath hasPrefix: [shadowPrefix stringByAppendingString: @"/"]]  )  ) {
        Log(@"Source path must be in %@ and target path must be in %@", L_AS_T_TEMP, shadowPrefix);
        exitOpenvpnstart(-1);
    }

    //
    // Copy target to temp, modify temp with files from source, then rename temp to target
    //
    NSString * tempPath = [L_AS_T_TEMP stringByAppendingPathComponent: NSUUID.UUID.UUIDString];
    NSError * err;

    if (  ! [gFileMgr copyItemAtPath: sourcePath toPath: tempPath error: &err]  ) {
        Log(@"Error trying to copy '%@' to '%@': %@", targetPath, tempPath, err);
        exitOpenvpnstart(-1);
    }

    //
    // Read through source:
    //      If a file is identical to the corresponding file in target, copy it to temp.
    //      Also copy a file that is an Info.plist, a user script, a key or certificate file, or
    //      a file in a .lproj folder.
    //

    NSArray * extensionsForKeysAndCerts = KEY_AND_CRT_EXTENSIONS;

    NSDirectoryEnumerator * dirE = [gFileMgr enumeratorAtPath: sourcePath];
    NSString * name;
    while (  (name = [dirE nextObject])  ) {

		NSString * sourceFullPath = [sourcePath stringByAppendingPathComponent: name];
		NSString * tempFullPath   = [tempPath   stringByAppendingPathComponent: name];
        NSString * targetFullPath = [targetPath stringByAppendingPathComponent: name];

		BOOL isDir = NO;
		if (  ! [gFileMgr fileExistsAtPath: sourceFullPath isDirectory: &isDir]  ) {
			Log(@"Disappeared! %@", sourceFullPath);
			return FALSE;
		}

		// Ignore Contents folder and Contents/Resources folder and Contents/Resources/*.lproj but process the _contents_ of the folders
		// Don't allow any other folders
		if (  isDir  ) {
			if (   [name isEqualToString: @"Contents"]
				|| [name isEqualToString: @"Contents/Resources"]
				|| (   [name hasPrefix: @"Contents/Resources/"]
					&& [name hasSuffix: @".lproj"]
					&& ([[name componentsSeparatedByString: @"/"] count] == 3)
					)
				) {
				continue;
			}

			Log(@"Unknown folder %@", sourceFullPath);
			return FALSE;
		}

		// Not a folder, must be a file

		// Ignore .DS_Store files in any folder; don't copy them
		if (  [[name lastPathComponent] isEqualToString: @".DS_Store"]  ) {
			continue;
		}

        // Any files that are identical to existing files are OK; update if requested (change timestamps)
        if (  [gFileMgr fileExistsAtPath: targetFullPath]  ) {
            if (  [gFileMgr contentsEqualAtPath: sourceFullPath andPath: targetFullPath]  ) {
                Log(@"Files are identical, accepting '%@'", sourceFullPath.lastPathComponent);
                if (  doUpdate  ) {
                    if (  ! forceCopyFileAsRoot(sourceFullPath, tempFullPath)  ) {
                        return FALSE;
                    }
                }

                continue;
            }
        }

		// enumeratorAtPath: yields "Contents/...", not "Name.tblk/Contents/...".
        if (   [name isEqualToString: @"Contents/Info.plist"]
            || [name isEqualToString: @"Contents/Resources/static-challenge-response.user.sh"]
            || [name isEqualToString: @"Contents/Resources/dynamic-challenge-response.user.sh"]
            || [name isEqualToString: @"Contents/Resources/password-replace.user.sh"]
            || [name isEqualToString: @"Contents/Resources/password-prepend.user.sh"]
            || [name isEqualToString: @"Contents/Resources/password-append.user.sh"]
            || (   [extensionsForKeysAndCerts containsObject: [name pathExtension]]
                && (name.pathComponents.count == 3)
                && [name.stringByDeletingLastPathComponent isEqualToString: @"Contents/Resources"]
                )
            || (   [name hasPrefix: @"Contents/Resources/"]
                && [name hasSuffix: @".lproj/Localizable.strings"]
                && (name.pathComponents.count == 4)
                )
			) {

            if (  doUpdate  ) {
                if (  ! forceCopyFileAsRoot(sourceFullPath, tempFullPath)  ) {
                    return FALSE;
                }
            }

            Log(@"Safe file; accepting '%@'", sourceFullPath);
            continue;
        }

		// A changed OpenVPN configuration file is OK if the new one is "safe"; update if requested
        if (  [sourceFullPath hasSuffix: @".tblk/Contents/Resources/config.ovpn"]  ) {
            if ( ! isSafeConfigFileForInstallOrUpdate(sourceFullPath)  ) {
                Log(@"config.ovpn in the new configuration at %@ is not safe", sourcePath);
                return FALSE;
            }
            if (  doUpdate  ) {
                if (  ! forceCopyFileAsRoot(sourceFullPath, tempFullPath)  ) {
                    return FALSE;
                }
            }

            continue;
        }

        Log(@"Unsafe file '%@'", sourceFullPath);
        return FALSE;
    }

    if (  doUpdate  ) {

        // Set permissions properly on the temp .tblk
        if (  ! secureOneFolderMaintainOwnership(tempPath, NO, gUidOfUser, YES)  ) {
            Log(@"Failed to set permissions of temp copy of .tblk");
            exitOpenvpnstart(-1);
        }

        if ( ! [gFileMgr tbForceRenamePath: tempPath toPath: targetPath]  ) {
            Log(@"Error trying to rename '%@' to '%@': %@", tempPath, targetPath, err);
            exitOpenvpnstart(-1);
        }

        Log(@"Renamed '%@' to '%@'", tempPath, targetPath);

        // Revert so private copy is identical to shadow copy
        NSString * displayName = [[targetPath
                                   substringFromIndex: shadowPrefix.length + 1]
                                  stringByDeletingPathExtension];
        Log(@"Will revertToShadow for '%@'", displayName);
        return revertToShadowWorker(displayName);
    }

    return TRUE;
}

static void verifySafeChangesAuthorized(void) {

    if (  gUidOfUser == 0  ) {
        Log(@"safe operations not allowed when running as root");
        exitOpenvpnstart(OPENVPNSTART_SAFE_OPERATION_NOT_OK);
    }

    // Make sure an admin has authorized safe updates
    id obj = [[NSDictionary dictionaryWithContentsOfFile: L_AS_T_PRIMARY_FORCED_PREFERENCES_PATH] objectForKey:@"allowNonAdminSafeConfigurationReplacement"];
    if (  ! (   [obj respondsToSelector: @selector(boolValue)]
             && [obj boolValue])  ) {
        Log(@"safe operations have not been approved by an administrator");
        exitOpenvpnstart(OPENVPNSTART_SAFE_OPERATION_NOT_OK);
    }

}

static void safeUpdate(NSString * sourcePath, NSString * targetPath, BOOL doUpdate) {

    // If doUpdate is TRUE:  Tests that a non-admin-authorized update may be done from sourcePath to targetPath, and does the update
    // If doUpdate is FALSE: Tests that a non-admin-authorized update may be done from sourcePath to targetPath

    BOOL ok = TRUE;

    verifySafeChangesAuthorized();

    errorExitIfDotDotOrSymlinkInPath(sourcePath);
    errorExitIfDotDotOrSymlinkInPath(targetPath);

    becomeRoot(@"do safeUpdate");
    {

        // If targetPath doesn't exist, create it as an empty folder
        if (  ! [gFileMgr fileExistsAtPath: targetPath]  ) {
            NSDictionary * attributes = @{NSFileOwnerAccountID      : @0,
                                          NSFileGroupOwnerAccountID : @0,
                                          NSFilePosixPermissions    : @0755};
            NSError * err = nil;
            if (  ! [gFileMgr createDirectoryAtPath: targetPath
                        withIntermediateDirectories: YES
                                         attributes: attributes
                                              error: &err]  ) {
                Log(@"createFileAtPath: error creating directory '%@'; error was %@", targetPath, err);
                exitOpenvpnstart(-1);
            }
        }

        ok = safeUpdateWorker(sourcePath, targetPath, doUpdate);

        if (   ok
            && doUpdate  ) {
            [gFileMgr tbRemovePathIfItExists: sourcePath];
        }
    }
    stopBeingRoot();

    if (  ! ok  ) {
        Log(@"SafeUpdate failed; source = %@; target = %@", sourcePath, targetPath);
        exitOpenvpnstart(OPENVPNSTART_SAFE_OPERATION_NOT_OK);
    }

    exitOpenvpnstart(OPENVPNSTART_SAFE_OPERATION_OK);
}

static void verifyConfigurationIsSafe(NSString * path) {

    NSArray * extensionsForKeysAndCerts = KEY_AND_CRT_EXTENSIONS;

    NSDirectoryEnumerator * dirE = [gFileMgr enumeratorAtPath: path];
    NSString * name;
    while (  (name = [dirE nextObject])  ) {

        NSString * fullPath = [path stringByAppendingPathComponent: name];

        BOOL isDir = NO;
        if (  ! [gFileMgr fileExistsAtPath: fullPath isDirectory: &isDir]  ) {
            Log(@"Disappeared! %@", fullPath);
            exitOpenvpnstart(OPENVPNSTART_SAFE_OPERATION_NOT_OK);
        }

        // Ignore Contents folder and Contents/Resources folder and Contents/Resources/*.lproj but process the _contents_ of the folders
        // Don't allow any other folders
        if (  isDir  ) {
            if (   [name isEqualToString: @"Contents"]
                || [name isEqualToString: @"Contents/Resources"]
                || (   [name hasPrefix: @"Contents/Resources/"]
                    && [name hasSuffix: @".lproj"]
                    && ([[name componentsSeparatedByString: @"/"] count] == 3)
                    )
                ) {
                continue;
            }

            Log(@"Unknown folder %@", fullPath);
            exitOpenvpnstart(OPENVPNSTART_SAFE_OPERATION_NOT_OK);
        }

        // Not a folder, must be a file

        // Ignore .DS_Store files in any folder; don't copy them
        if (  [[name lastPathComponent] isEqualToString: @".DS_Store"]  ) {
            continue;
        }

        // Info.plist, user-mode scripts, and certificate and key files, and *.lproj/Localizable.strings files are OK
        if (   [fullPath hasSuffix: @".tblk/Contents/Info.plist"]
            || [fullPath hasSuffix: @".tblk/Contents/Resources/static-challenge-response.user.sh"]
            || [fullPath hasSuffix: @".tblk/Contents/Resources/dynamic-challenge-response.user.sh"]
            || [fullPath hasSuffix: @".tblk/Contents/Resources/password-replace.user.sh"]
            || [fullPath hasSuffix: @".tblk/Contents/Resources/password-prepend.user.sh"]
            || [fullPath hasSuffix: @".tblk/Contents/Resources/password-append.user.sh"]
            || (   [extensionsForKeysAndCerts containsObject: [name pathExtension]]
                && [[fullPath stringByDeletingLastPathComponent] hasSuffix: @".tblk/Contents/Resources"]
                )
            || (   [name hasPrefix: @"Contents/Resources/"]
                && [name hasSuffix: @".lproj/Localizable.strings"]
                && ([[name componentsSeparatedByString: @"/"] count] == 4)
                && [[fullPath stringByDeletingLastPathComponent] hasSuffix: @".tblk/Contents/Resources"]
                )

            ) {

            continue;
        }

        // A changed configuration file is OK if the new one is "safe"; update if requested
        if (  [fullPath hasSuffix: @".tblk/Contents/Resources/config.ovpn"]  ) {
            if ( ! isSafeConfigFileForInstallOrUpdate(fullPath)  ) {
                Log(@"config.ovpn in the new configuration at %@ is not safe", path);
                exitOpenvpnstart(OPENVPNSTART_SAFE_OPERATION_NOT_OK);
            }

            continue;
        }

        // No other files are allowed
        Log(@"'%@' is not allowed in a safe configuration", name);
        exitOpenvpnstart(OPENVPNSTART_SAFE_OPERATION_NOT_OK);
    }
}

static void safeDelete(NSString * displayName) {

    verifySafeChangesAuthorized();

    NSString * prefix  = [[L_AS_T_USERS
                           stringByAppendingPathComponent: userName()]
                          stringByAppendingPathComponent: displayName];  // removes trailing "/"
    NSString * path;
    if (  [displayName hasSuffix: @"/"]  ) {
        path = prefix;
    } else {
        path = [prefix stringByAppendingPathExtension: @"tblk"];
    }

    errorExitIfDotDotOrSymlinkInPath(path);

    BOOL ok;

    becomeRoot(@"Delete a safe configuration or folder");
    {
        verifyConfigurationIsSafe(path);

        // Delete the shadow copy
        ok = [gFileMgr tbRemoveFileAtPath: path handler: nil];

        //
        // Delete the private copy
        //
        path = [[[userHome()
                  stringByAppendingPathComponent: L_AS_T]
                 stringByAppendingPathComponent: @"Configurations"]
                stringByAppendingPathComponent: displayName];
        if (  ! [displayName hasSuffix: @"/"]  ) {
            path = [path stringByAppendingPathExtension: @"tblk"];
        }

        ok = [gFileMgr tbRemoveFileAtPath: path handler: nil] && ok;

    }
    stopBeingRoot();

    exitOpenvpnstart(  ok
                     ? OPENVPNSTART_SAFE_OPERATION_OK
                     : OPENVPNSTART_SAFE_OPERATION_NOT_OK);
}

static void safeRename(NSString * oldDisplayName, NSString * newDisplayName) {

    verifySafeChangesAuthorized();

    NSString * prefix  = [L_AS_T_USERS stringByAppendingPathComponent: userName()];
    NSString * oldPath = [[prefix stringByAppendingPathComponent: oldDisplayName] stringByAppendingPathExtension: @"tblk"];
    NSString * newPath = [[prefix stringByAppendingPathComponent: newDisplayName] stringByAppendingPathExtension: @"tblk"];

    verifyConfigurationIsSafe(oldPath);
    errorExitIfDotDotOrSymlinkInPath(oldPath);
    errorExitIfDotDotOrSymlinkInPath(newPath);

    BOOL ok = TRUE;

    becomeRoot(@"Rename a safe configuration");
    {
        if (  [gFileMgr fileExistsAtPath: newPath]  ) {
            Log(@"safeRename failed; newPath exists: newPath = %@; oldPath = %@", oldPath, newPath);
            ok = FALSE;
        }

        ok = ok && [gFileMgr tbForceRenamePath: oldPath toPath: newPath];
    }
    stopBeingRoot();

    exitOpenvpnstart(  ok
                     ? OPENVPNSTART_SAFE_OPERATION_OK
                     : OPENVPNSTART_SAFE_OPERATION_NOT_OK);
}

//**************************************************************************************************************************

static OSStatus updateTunnelblickApp(int argc, char * argv[]) {

    if (  argc != 6  ) {
        Log(@"Wrong number of arguments");
        exitOpenvpnstart(-1);
    }

    // Make sure an admin has authorized safe updates
    id obj = [[NSDictionary dictionaryWithContentsOfFile: L_AS_T_PRIMARY_FORCED_PREFERENCES_PATH] objectForKey:@"TBUpdaterAllowNonAdminToUpdateTunnelblick"];
    if (  ! (   [obj respondsToSelector: @selector(boolValue)]
             && [obj boolValue])  ) {
        Log(@"updateTunnelblickApp has not been approved by an administrator");
        exitOpenvpnstart(-1);
    }

    NSString * updateSignature       = [NSString stringWithUTF8String: argv[2]];
    NSString * username              = [NSString stringWithUTF8String: argv[3]];
    NSString * versionAndBuildString = [NSString stringWithUTF8String: argv[4]];
    NSString * tunnelblickPidString  = [NSString stringWithUTF8String: argv[5]];

    pid_t tunnelblickPid = [tunnelblickPidString intValue];

    NSString * updateZipPath = [[[@"/Users/"
                                   stringByAppendingPathComponent: username]
                                  stringByAppendingPathComponent: L_AS_T]
                                 stringByAppendingPathComponent: @"tunnelblick-update.zip"];
    if (  ! [gFileMgr fileExistsAtPath: updateZipPath]  ) {
        Log(@"updateTunnelblickApp: No file at %@", updateZipPath);
        exitOpenvpnstart(-1);
    }

    BOOL result;

    becomeRoot(@"run updateTunnelblick()");
    {

        result = updateTunnelblick(updateZipPath, updateSignature, versionAndBuildString, gUidOfUser, gGidOfUser, tunnelblickPid);

    }
    stopBeingRoot();

    if (  ! result  ) {
        exitOpenvpnstart(-1);
    }

    return EXIT_SUCCESS;
}

//**************************************************************************************************************************

static NSDictionary * dictionaryWithContentsOfItemAtPath(NSString * path) {

    // If the item at path begins with a period ("."), returns nil.
    //
    // If the item at "path" is a directory with no files in it or in anyof its subdirectories, returns nil.
    //
    // If the item at "path" is a file, returns a dictionary with one entry:
    //        {name of the item : data with the contents of the item}
    //
    // If the item at "path" is a symlink, returns a dictionary with one entry:
    //        {name of the item : data with the contents of the target of the symlink}
    //
    // If the item at "path" is a directory, returns a dictionary with one entry:
    //        {name of the item with a slash appended to it : dictionary with one or more entries}
    //
    // Otherwise returns nil.

    NSError * err = nil;

    NSString * name = path.lastPathComponent;
    if (  [name hasPrefix: @"."]  ) {
        return nil;
    }

    NSDictionary * attributes = [gFileMgr attributesOfItemAtPath: path
                                                           error: &err];

    if (   [attributes.fileType isEqualToString: NSFileTypeRegular]
        || [attributes.fileType isEqualToString: NSFileTypeSymbolicLink]  ) {

        // File or symlink

        NSData * contents = [gFileMgr contentsAtPath: path];
        if (  ! contents  ) {
            Log(@"dictionaryWithContentsOfItemAtPath: Contents not available at '%@'", path);
            exitOpenvpnstart(-1);
            return nil; // Satisfy static checking
        }

        return @{name : contents};
    }

    if (  ! [attributes.fileType isEqualToString: NSFileTypeDirectory]  ) {
        Log(@"dictionaryWithContentsOfItemAtPath: Item is not a file or directory '%@'", path);
        exitOpenvpnstart(-1);
    }

    // Directory. Create a dictionary with one entry per item in the directory

    NSMutableDictionary * dict = [[NSMutableDictionary.alloc initWithCapacity:10] autorelease];

    NSString * relativePath;
    NSDirectoryEnumerator * dirE = [gFileMgr enumeratorAtPath: path];
    if (  ! dirE  ) {
        Log(@"dictionaryWithContentsOfItemAtPath: Could not get enumerator at '%@'", path);
        exitOpenvpnstart(-1);
    }

    while (  (relativePath = dirE.nextObject)) {

        [dirE skipDescendants];

        if (  [relativePath.lastPathComponent hasPrefix: @"."]  ) {
            continue;
        }

        NSString * fullPath = [path stringByAppendingPathComponent: relativePath];
        NSDictionary * contents = dictionaryWithContentsOfItemAtPath(fullPath);
        if (  contents  ) {
            [dict setObject: contents.allValues.firstObject forKey: contents.allKeys.firstObject];
        }
    }

    if (  dict.count == 0  ) {
        return nil;
    }

    name = [name stringByAppendingString: @"/"];    // Indicate it is a directory, not a file

    return @{name : [NSDictionary dictionaryWithDictionary: dict]};
}

static void createFileAtPath(NSString * path,
                             NSData   * contents) {

    // Create a file with the specified contents. Creates parent folders if they don't exist.

    errorExitIfDotDotOrSymlinkInPath(path);

    NSError * err = nil;

    NSDictionary * attributes = @{NSFileOwnerAccountID      : @0,
                                  NSFileGroupOwnerAccountID : @0,
                                  NSFilePosixPermissions    : @0600};

    becomeRoot(@"createFileAtPath: output a file (and maybe its enclosing folder(s)");
    {

        //
        // Create a folder to contain the file if the folder doesn't exist already
        //
        NSString * containerPath = path.stringByDeletingLastPathComponent;

        if (  ! [gFileMgr fileExistsAtPath: containerPath]  ) {
            if (  ! [gFileMgr createDirectoryAtPath: containerPath
                        withIntermediateDirectories: YES
                                         attributes: attributes
                                              error: &err]  ) {
                stopBeingRoot();
                Log(@"createFileAtPath: error creating outer directory at '%@'; error was %@", path, err);
                exitOpenvpnstart(-1);
            }
        }

        //
        // Create the file
        //
        if (  ! [gFileMgr createFileAtPath: path
                                  contents: contents
                                attributes: attributes]  ) {
            Log(@"createFileAtPath: error creating file at '%@'", path);
            stopBeingRoot();
            exitOpenvpnstart(-1);
        }

    }
    stopBeingRoot();
}

static void outputToPathFromDictionary(NSString     * path,
                                       NSDictionary * dict) {

    // Creates the files in a dictionary created by dictionaryWithContentsOfItemAtPath() to the specified path.

    NSString * key;
    NSEnumerator * e = dict.keyEnumerator;
    if (  ! e  ) {
        Log(@"outputToPathFromDictionary: Can't get enumerator for dictionary %@ to output to path at '%@'", dict, path);
        exitOpenvpnstart(-1);
    }

    while (  (key = e.nextObject)  ) {

        id obj = [dict objectForKey: key];

        if (  [key hasSuffix: @"/"]  ) {

            // Subfolder; recursive call:
            NSString * keyWithoutSlashAtEnd = [key substringToIndex: key.length - 1];
            NSString * newPath = [path stringByAppendingPathComponent: keyWithoutSlashAtEnd];
            NSDictionary * newDict = (NSDictionary *)obj;

            outputToPathFromDictionary(newPath, newDict);

        } else {

            // File
            NSString * newPath = [path stringByAppendingPathComponent: key];
            if (  [key hasPrefix: @"/"]) {
                Log(@"Apparent attack detected: absolute paths are not allowed in dictionaries; key (path) was '%@'", key);
                exitOpenvpnstart(-1);
            }
            createFileAtPath(newPath, (NSData *)obj);
        }
    }
}

static void exitIfContentsAreNotReasonable(NSString * path) {

    NSString * errMsg;

    if (  [path hasPrefix: L_AS_T_TEMP]  ) {

        becomeRootToAccessPath(path, @"run allFilesAreReasonableIn()");
        {

            if (  nil != (errMsg = allFilesAreReasonableIn(path))  ) {
                Log(@"%@", errMsg);
                exitOpenvpnstart(-1);
            }

        }
        stopBeingRootToAccessPath(path);

    } else {
        if (  nil != (errMsg = allFilesAreReasonableIn(path))  ) {
            Log(@"%@", errMsg);
            exitOpenvpnstart(-1);
        }
    }
    return;
}

static NSString * pathOfNewSecureCopyOfUserItem(NSString * insecurePath) {

    // Copies a user-space (insecure) filesystem item (a file or directory) to a new,
    // uniquely-named secure item and returns the absolute path of the new item.
    // (Thus, any return value which does not begin with a "/" is an error message.)
    //
    // Reads in the item and creates an NSDictionary, then outputs a copy of the item to a
    // secure location from the contents of the NSDictionary. This is done before obtaining
    // admin authorization so that the user can't detect the reading of the user-provided
    // data and modify it after admin authorization is received but before processing the
    // user-provided data.
    //
    // The dictionary is hierarchical:
    //     * keys are paths to a file (relative to the initial path as an NSString), and
    //     * values are contents of the corresponding file as an NSData object).
    //
    // NOTE: The contents of the targets of symlinks is copied, not the symlinks themselves.

    //
    // IMPORTANT: RUN AS USER TO ACCESS USER-PROVIDED INFO
    //
    verifyRunningAsUser();

    //
    // Standardize the path and resolve symlinks.
    //
    NSString * standardizedPath = insecurePath.stringByStandardizingPath;
    NSString * path = standardizedPath.stringByResolvingSymlinksInPath;
    if (  ! path  ) {
        return [NSString stringWithFormat: @"pathOfNewSecureCopyOfUserItem: Could not get a resolved, standardized path for '%@'", path];
    }

    exitIfContentsAreNotReasonable(path);

    //
    // Get a dictionary with the contents of the path.
    //
    NSDictionary * pathContents = dictionaryWithContentsOfItemAtPath(path);

    if (  ! pathContents  ) {
        return [NSString stringWithFormat: @"pathOfNewSecureCopyOfUserItem: No files at or in '%@'", path];
    }

    //
    // Output the dictionary's contents to a new, unique, secure path and return the path of the copy
    //
    NSString * itemName = [[@"SecureCopy-"
                            stringByAppendingString: NSUUID.UUID.UUIDString]
                           stringByAppendingString: @"--"];
    NSString * outputPath = [L_AS_T_TEMP stringByAppendingPathComponent: itemName];

    outputToPathFromDictionary(outputPath, pathContents);

    NSString * finalOutputPath = [outputPath
                         stringByAppendingPathComponent: path.lastPathComponent];

    // Check the copy to make sure, in case something was changed while we created the copy
    exitIfContentsAreNotReasonable(outputPath);

    return finalOutputPath;
}

static void copyUserItemToNewSecureItem(NSString * insecurePath) {

    NSString * result = pathOfNewSecureCopyOfUserItem(insecurePath);

    appendLogWithoutTrailingLF(result);
}


static NSString * pathForNewSecureItemFromXML(NSString * xml) {

    NSString * xmlUnescaped = [xml stringByReplacingOccurrencesOfString: @"\\Q" withString: @"\""];
    
    NSData * data = [xmlUnescaped dataUsingEncoding: NSUTF8StringEncoding];
    if (  ! data  ) {
        Log(@"Could not decode XML");
        exitOpenvpnstart(-1);
        return nil;
    }

    NSPropertyListFormat format = NSPropertyListXMLFormat_v1_0;
    NSError * parseError = nil;
    id propertyList = [NSPropertyListSerialization propertyListWithData: data
                                                                options: NSPropertyListImmutable
                                                                 format: &format
                                                                  error: &parseError];
    if (  ! propertyList  ) {
        Log(@"Invalid property-list data: %@", parseError);
        exitOpenvpnstart(-1);
        return nil;
    }
    if (  ! [propertyList isKindOfClass:[NSDictionary class]]  ) {
        Log(@"Expected a dictionary at the property-list root");
        exitOpenvpnstart(-1);
        return nil;
    }

    NSDictionary * dict = propertyList;

    //
    // Output the dictionary's contents to a new, unique, secure path and return the path of the copy
    //
    NSString * itemName = [[@"SecureCopy-"
                            stringByAppendingString: NSUUID.UUID.UUIDString]
                           stringByAppendingString: @"--"];
    NSString * outputPath = [L_AS_T_TEMP stringByAppendingPathComponent: itemName];

    outputToPathFromDictionary(outputPath, dict);

    return outputPath;
}

static void pathOfNewSecureItemFromXML(NSString * xml) {

    NSString * path = pathForNewSecureItemFromXML(xml);

    appendLogWithoutTrailingLF(path);
}

static void scriptStatusForTblk(NSString * tblkPath) {

    if (  ! [tblkPath hasPrefix: L_AS_T_TEMP]  ) {
        Log(@"Not in %@: '%@'", L_AS_T_TEMP, tblkPath);
        exitOpenvpnstart(OPENVPNSTART_NEED_USER_ROOT_SCRIPT_ERROR);
    }

    BOOL usesRealMacAddress = NO;
    BOOL hasRootScripts = YES;
    BOOL hasUserScripts = YES;

    becomeRoot(@"Scan for scripts in a configuration");
    {

        NSString * contents = [ConfigurationParser inspectedContentsAtPath: configPathFromTblkPath(tblkPath)
                                                       usesRealMacAddress: &usesRealMacAddress];
        if (  ! contents  ) {
            stopBeingRoot();
            exitOpenvpnstart(OPENVPNSTART_NEED_USER_ROOT_SCRIPT_ERROR);
        }
        ConfigurationParser * parser = [ConfigurationParser parsedConfigurationWithString: contents];
        if ( ! parser  ) {
            stopBeingRoot();
            NSLog(@"Could not create a ConfigurationParser for %@", tblkPath);
            exitOpenvpnstart(OPENVPNSTART_NEED_USER_ROOT_SCRIPT_ERROR);
        }

        hasRootScripts = ! [parser doesNotContainAnyUnsafeOptions];

        hasUserScripts = NO;
        NSDirectoryEnumerator * dirE = [gFileMgr enumeratorAtPath: tblkPath];
        if (  dirE == nil) {
            stopBeingRoot();
            NSLog(@"Could not obtain a directory enumerator for %@", tblkPath);
            exitOpenvpnstart(OPENVPNSTART_NEED_USER_ROOT_SCRIPT_ERROR);
        }

        NSString * subPath;
        while (  (subPath = [dirE nextObject])  ) {
            if (  [subPath hasSuffix: @".user.sh"]  ) {
                hasUserScripts = YES;
            } else if (  [subPath hasSuffix: @".sh"]  ) {
                hasRootScripts = YES;
            } else if (  [subPath.pathExtension isEqualToString: @"tblk"]  ) {
                // An authorized shadow update moves the entire tree, including nested configurations.
                NSString * nestedPath = [tblkPath stringByAppendingPathComponent: subPath];
                if (  ! [ConfigurationParser inspectedContentsAtPath: configPathFromTblkPath(nestedPath)
                                                  usesRealMacAddress: &usesRealMacAddress]  ) {
                    stopBeingRoot();
                    exitOpenvpnstart(OPENVPNSTART_NEED_USER_ROOT_SCRIPT_ERROR);
                }
            }
        }
    }
    stopBeingRoot();

    // Report the privacy option separately; it does not require script authorization.
    if (  usesRealMacAddress  ) {
        appendLogWithoutTrailingLF(OPENVPN_USE_REAL_MAC_ADDRESS_AS_IV_HWADDR);
    }

    if (  hasRootScripts  ) {
        if (  hasUserScripts  ) {
            exitOpenvpnstart(OPENVPNSTART_NEED_BOTH_USER_ROOT_SCRIPT_AUTH);
        } else {
            exitOpenvpnstart(OPENVPNSTART_NEED_ROOT_SCRIPT_AUTH);
        }
    } else if (  hasUserScripts  ) {
        exitOpenvpnstart(OPENVPNSTART_NEED_USER_SCRIPT_AUTH);
    }

    exitOpenvpnstart(OPENVPNSTART_DO_NOT_NEED_SCRIPT_AUTH);
}

static void pruneSecureTemporaryFolder(void) {

    // Removes items in Tunnelblick's secure temporary folder (L_AS_T_TEMP)
    // that were created more than 24 hours ago

    NSDate * oneDayAgo = [NSDate dateWithTimeIntervalSinceNow: - SECONDS_PER_DAY];

    becomeRootToAccessPath(L_AS_T_TEMP, @"to prune L_AS_T_TEMP");
    {

        NSDirectoryEnumerator * dirE = [gFileMgr enumeratorAtPath: L_AS_T_TEMP];
        NSString * subpath;
        while (  (subpath = dirE.nextObject)  ) {
            [dirE skipDescendants];

            NSError * err;
            NSString * fullPath = [L_AS_T_TEMP stringByAppendingPathComponent: subpath];
            NSDictionary * attributes = [gFileMgr attributesOfItemAtPath: fullPath
                                                                   error: &err];
            if (  attributes == nil  ) {
                Log(@"Could not get attributes of item at '%@'; error was %@", fullPath, err);
            } else {
                NSDate * dateCreated = [attributes fileCreationDate];
                if (  [dateCreated isLessThan: oneDayAgo]  ) {
                    [gFileMgr tbRemovePathIfItExists: fullPath];
                }
            }
        }

    }
    stopBeingRootToAccessPath(L_AS_T_TEMP);
}

//**************************************************************************************************************************

static int startVPN(NSString * configFile,
                    unsigned   port,
                    unsigned   useScripts,
                    BOOL       skipScrSec,
                    unsigned   cfgLocCode,
                    BOOL       noMonitor,
                    unsigned   bitMask,
                    NSString * leasewatchOptions,
                    NSString * openvpnVersion,
                    NSString * managementPassword) {

    // Tries to start an openvpn connection (up to ten times if not starting from GUI).
    // Returns OPENVPNSTART_COULD_NOT_START_OPENVPN (having output a message to stderr) if any other error occurs

    NSString * folderPath = nil;
    if (  [openvpnVersion hasSuffix: SUFFIX_FOR_OPENVPN_BINARY_IN_L_AS_T_OPENVPN]  ) {
        openvpnVersion = [openvpnVersion substringToIndex: [openvpnVersion length] - [SUFFIX_FOR_OPENVPN_BINARY_IN_L_AS_T_OPENVPN length]];
        folderPath = L_AS_T_OPENVPN;
    } else {
        folderPath = [gResourcesPath stringByAppendingPathComponent: @"openvpn"];
    }
    NSString * openvpnPath = openvpnToUsePath(folderPath, openvpnVersion);
    NSString * downRootPath = [[openvpnPath stringByDeletingLastPathComponent]
                               stringByAppendingPathComponent: @"openvpn-down-root.so"];

    NSString * scriptNumString;
    unsigned scriptNum = (useScripts & OPENVPNSTART_USE_SCRIPTS_SCRIPT_MASK) >> OPENVPNSTART_USE_SCRIPTS_SCRIPT_SHIFT_COUNT;
    if (  scriptNum == 0) {
        scriptNumString = @"";
    } else {
        scriptNumString = [NSString stringWithFormat: @"%u.", scriptNum];
    }

    NSString * upscriptPath              = [gResourcesPath stringByAppendingPathComponent: [NSString stringWithFormat: @"client.%@up.osx.sh",                     scriptNumString]];
    NSString * downscriptPath            = [gResourcesPath stringByAppendingPathComponent: [NSString stringWithFormat: @"client.%@down.osx.sh",                   scriptNumString]];
    NSString * upscriptNoMonitorPath     = [gResourcesPath stringByAppendingPathComponent: [NSString stringWithFormat: @"client.%@nomonitor.up.osx.sh",           scriptNumString]];
    NSString * downscriptNoMonitorPath   = [gResourcesPath stringByAppendingPathComponent: [NSString stringWithFormat: @"client.%@nomonitor.down.osx.sh",         scriptNumString]];

    NSString * newUpscriptPath           = [gResourcesPath stringByAppendingPathComponent: [NSString stringWithFormat: @"client.%@up.tunnelblick.sh",             scriptNumString]];
    NSString * newDownscriptPath         = [gResourcesPath stringByAppendingPathComponent: [NSString stringWithFormat: @"client.%@down.tunnelblick.sh",           scriptNumString]];
    NSString * newRoutePreDownscriptPath = [gResourcesPath stringByAppendingPathComponent: [NSString stringWithFormat: @"client.%@route-pre-down.tunnelblick.sh", scriptNumString]];
    NSString * standardRoutePreDownscriptPath = [[newRoutePreDownscriptPath copy] autorelease];

    NSString * tblkPath = nil;  // Path to .tblk, or nil if configuration is .conf or .ovpn.

    NSString * cdFolderPath = nil;

    // Do not disable logging if starting when computer starts
    if (  (bitMask & OPENVPNSTART_NOT_WHEN_COMPUTER_STARTS) == 0  ) {
        bitMask = bitMask & ( ~ OPENVPNSTART_DISABLE_LOGGING );
        Log(@"Warning: The bitMask setting to disable OpenVPN logging is being ignored because the configuration is starting when the computer starts");
    }
    // Determine path to the configuration file and the --cd folder
    switch (cfgLocCode) {
        case CFG_LOC_PRIVATE:
            Log(@"Private configurations may no longer be connected directly. Use a secure (shadow) copy of a private configuration.");   // Shouldn't get this far!
            exitOpenvpnstart(-1);
            break;

        case CFG_LOC_ALTERNATE:
            if (  gUidOfUser == 0  ) {
                Log(@"Invalid cfgLocCode (alternate configuration not allowed when running as root)");
                exitOpenvpnstart(-1);
            }

            cdFolderPath = [NSString stringWithFormat:@"%@/%@", L_AS_T_USERS, userName()];  // Will be set below BECAUSE this is a .tblk.
            gConfigPath  = [[cdFolderPath stringByAppendingPathComponent: configFile] copy];
            break;

        case CFG_LOC_DEPLOY:
            cdFolderPath = gDeployPath; // Will be set below IF this is a .tblk.
            gConfigPath  = [[gDeployPath stringByAppendingPathComponent: configFile] copy];
            break;

        case CFG_LOC_SHARED:
            if (  ! [[configFile pathExtension] isEqualToString: @"tblk"]) {
                Log(@"Only Tunnelblick VPN Configurations (.tblk packages) may connect from /Library/Application Support/Tunnelblick/Shared");
                exitOpenvpnstart(-1);
            }
            cdFolderPath = L_AS_T_SHARED; // Will be set below BECAUSE this is a .tblk.
            gConfigPath  = [[L_AS_T_SHARED stringByAppendingPathComponent: configFile] copy];
            break;

        default:
            Log(@"Syntax error: Invalid cfgLocCode (%d)", cfgLocCode);
            exitOpenvpnstart(OPENVPNSTART_RETURN_SYNTAX_ERROR);
            return -1; // Make analyzer happy
    }

    if (  [[gConfigPath pathExtension] isEqualToString: @"tblk"]) {

        // A .tblk package: check that it is secured, override any code above that sets directoryPath, and set the actual configuration path
        exitIfTblkNeedsRepair();    // No TOCTOU vulnerability because the .tblk cannot be written to by the user.

        tblkPath = gConfigPath;
        NSString * cfg = configPathFromTblkPath(gConfigPath);
        if (  ! cfg  ) {
            Log(@"Unable to find configuration file in %@", gConfigPath);
            exitOpenvpnstart(-1);
        }
        cdFolderPath = [gConfigPath stringByAppendingPathComponent: @"Contents/Resources"];
        gConfigPath = [cfg copy];
    } else {
        exitIfOvpnNeedsRepair();
        if (  ! [gConfigPath hasPrefix: [gDeployPath stringByAppendingString: @"/"]]  ) { // Not a .tblk, so check that it is Deployed
            Log(@"Configuration is not Deployed and not a .tblk");
            exitOpenvpnstart(-1);
        }
    }

    // If  we're starting when the computer starts or port = 0, get a free port.
    // Otherwise use the specified port, warning if that port isn't in the dynamic/private/emphemeral range.
    if (   (port == 0)
        || ( (bitMask & OPENVPNSTART_NOT_WHEN_COMPUTER_STARTS) == 0 )  ) {
        port = getFreePort();
    } else if (   (port < MIN_MANAGEMENT_INTERFACE_PORT_NUMBER)
               || (port > MAX_MANAGEMENT_INTERFACE_PORT_NUMBER)  ) {
        Log(@"Warning: specified port %u for OpenVPN management interface is not between %u and %u, inclusive",
                port, MIN_MANAGEMENT_INTERFACE_PORT_NUMBER, MAX_MANAGEMENT_INTERFACE_PORT_NUMBER);
    }
    if (  port == 0  ) {
        Log(@"Unable to find a free port to connect to the management interface");
        exitOpenvpnstart(-1);
    }

    // Delete old OpenVPN log files and script log files for this configuration
    deleteLogFiles(configFile, cfgLocCode);

    // If not logging, send the log to /dev/null and set verb level to 0
    // If logging, create a new, empty OpenVPN log file (we create the script log later) and use the verb level encoded in useScripts
    //             but don't set the verb level if it should be left to the configuration file or the OpenVPN default level.
    NSString * logPath    = @"/dev/null";
    NSString * verbString = @"0";
    if (  (bitMask & OPENVPNSTART_DISABLE_LOGGING) == 0  ) {
        logPath = createOpenVPNLog(configFile, cfgLocCode, port);
        unsigned verbLevel = (  (useScripts & OPENVPNSTART_VERB_LEVEL_SCRIPT_MASK) >> OPENVPNSTART_VERB_LEVEL_SHIFT_COUNT  );
        if (  verbLevel == TUNNELBLICK_CONFIG_LOGGING_LEVEL  ) {
            verbString = nil;
        } else {
            verbString = [NSString stringWithFormat: @"%u", verbLevel];
        }
    }

    // Set up the arguments that go in the OpenVPN command line

    // Specify daemon and log path first, so the config file cannot override them, and specify the working directory for the config
    NSMutableArray* arguments = [NSMutableArray arrayWithObjects:

                                 // Specify daemon and log path first, so the config file cannot override them,
                                 // and specify the working directory for the config and the machine-readable log format
                                 @"--daemon",
                                 @"--log-append",        logPath,
                                 @"--cd",         cdFolderPath,
                                 nil];

    [arguments addObject: @"--machine-readable-output"];

    // Set IV_GUI_VER using the "--setenv" option
    // We get the Info.plist contents as follows because NSBundle's objectForInfoDictionaryKey: method returns the object as it was at
    // compile time, before the TBBUILDNUMBER is replaced by the actual build number (which is done in the final run-script that builds Tunnelblick)
    // By constructing the path, we force the objects to be loaded with their values at run time.
    NSString * plistPath    = [[[[NSBundle mainBundle] bundlePath]
                                stringByDeletingLastPathComponent] // Remove /Resources
                               stringByAppendingPathComponent: @"Info.plist"];
    NSDictionary * infoDict = [NSDictionary dictionaryWithContentsOfFile: plistPath];
    NSString * bundleId     = [infoDict objectForKey: @"CFBundleIdentifier"];
    NSString * buildNumber  = [infoDict objectForKey: @"CFBundleVersion"];
    NSString * fullVersion  = [infoDict objectForKey: @"CFBundleShortVersionString"];
    NSString * guiVersion   = [NSString stringWithFormat: @"\"%@ %@ %@\"", bundleId, buildNumber, fullVersion];
    [arguments addObject: @"--setenv"];
    [arguments addObject: @"IV_GUI_VER"];
    [arguments addObject: guiVersion];

    // Optionally specify verb level before the configuration file, so the configuration file can override it while it is being processed
    if (  verbString  ) {
        [arguments addObject: @"--verb"];
        [arguments addObject: verbString];
    }

    // Process options in the configuration file
    [arguments addObject: @"--config"];
    [arguments addObject: gConfigPath];

    // Set the TUNNELBLICK_CONFIG_FOLDER environment variable to the path of the folder containing the configuration file
    [arguments addObject: @"--setenv"];
    [arguments addObject: @"TUNNELBLICK_CONFIG_FOLDER"];
    [arguments addObject: [gConfigPath stringByDeletingLastPathComponent]];

    // Optionally specify verb level after the configuration file, so we override it
    if (  verbString  ) {
        [arguments addObject: @"--verb"];
        [arguments addObject: verbString];
    }

    // Set the working directory again, in case it was changed in the configuration file
    [arguments addObject: @"--cd"];
    [arguments addObject: cdFolderPath];

    // Specify the --management option and the rest of the options after the config file, so they override any correspondng options in it
    [arguments addObject: @"--management"];
    [arguments addObject: @"127.0.0.1"];
    [arguments addObject: [NSString stringWithFormat:@"%u", port]];
    [arguments addObject: managementPasswordFilePath(configFile)];

    [arguments addObject: @"--setenv"];
    [arguments addObject: @"IV_SSO"];
    [arguments addObject: @"webauth,crtext"];

    if (  (bitMask & OPENVPNSTART_TEST_MTU) != 0  ) {
        [arguments addObject: @"--mtu-test"];
    }

    if (  (bitMask & OPENVPNSTART_NOT_WHEN_COMPUTER_STARTS) != 0  ) {
        [arguments addObject: @"--management-query-passwords"];
        [arguments addObject: @"--management-hold"];
    }

    if (  (bitMask & OPENVPNSTART_USE_REDIRECT_GATEWAY_DEF1) != 0  ) {
        [arguments addObject: @"--redirect-gateway"];
        [arguments addObject: @"def1"];
    }

    if( ! skipScrSec ) {        // permissions must allow us to call the up and down scripts or scripts defined in config
        [arguments addObject: @"--script-security"];
        [arguments addObject: @"2"];
    }

    // Figure out which scripts to use (if any)
    // For backward compatibility, we only use the "new" (-tunnelblick-argument-capable) scripts if there are no old scripts
    // This would normally be the case, but if someone's custom build inserts replacements for the old scripts, we will use the replacements instead of the new scripts

    if(  (useScripts & OPENVPNSTART_USE_SCRIPTS_RUN_SCRIPTS) != 0  ) {  // 'Set nameserver' specified, so use our standard scripts or Deploy/<config>.up.sh and Deploy/<config>.down.sh
        if (  cfgLocCode == CFG_LOC_DEPLOY  ) {
            NSString * deployScriptPath                 = [gDeployPath    stringByAppendingPathComponent: [configFile stringByDeletingPathExtension]];
            NSString * deployUpscriptPath               = [deployScriptPath stringByAppendingPathExtension: [NSString stringWithFormat: @"%@up.sh",                         scriptNumString]];
            NSString * deployDownscriptPath             = [deployScriptPath stringByAppendingPathExtension: [NSString stringWithFormat: @"%@down.sh",                       scriptNumString]];
            NSString * deployUpscriptNoMonitorPath      = [deployScriptPath stringByAppendingPathExtension: [NSString stringWithFormat: @"%@nomonitor.up.sh",               scriptNumString]];
            NSString * deployDownscriptNoMonitorPath    = [deployScriptPath stringByAppendingPathExtension: [NSString stringWithFormat: @"%@nomonitor.down.sh",             scriptNumString]];
            NSString * deployNewUpscriptPath            = [deployScriptPath stringByAppendingPathExtension: [NSString stringWithFormat: @"%@up.tunnelblick.sh",             scriptNumString]];
            NSString * deployNewDownscriptPath          = [deployScriptPath stringByAppendingPathExtension: [NSString stringWithFormat: @"%@down.tunnelblick.sh",           scriptNumString]];
            NSString * deployNewRoutePreDownscriptPath  = [deployScriptPath stringByAppendingPathExtension: [NSString stringWithFormat: @"%@route-pre-down.tunnelblick.sh", scriptNumString]];

            if (  noMonitor  ) {
                if (  [gFileMgr fileExistsAtPath: deployUpscriptNoMonitorPath]  ) {
                    upscriptPath = deployUpscriptNoMonitorPath;
                } else if (  [gFileMgr fileExistsAtPath: deployUpscriptPath]  ) {
                    upscriptPath = deployUpscriptPath;
                } else if (  [gFileMgr fileExistsAtPath: upscriptNoMonitorPath]  ) {
                    upscriptPath = upscriptNoMonitorPath;
                } else if (  [gFileMgr fileExistsAtPath: deployNewUpscriptPath]  ) {
                    upscriptPath = deployNewUpscriptPath;
                } else {
                    upscriptPath = newUpscriptPath;
                }
                if (  [gFileMgr fileExistsAtPath: deployDownscriptNoMonitorPath]  ) {
                    downscriptPath = deployDownscriptNoMonitorPath;
                } else if (  [gFileMgr fileExistsAtPath: deployDownscriptPath]  ) {
                    downscriptPath = deployDownscriptPath;
                } else if (  [gFileMgr fileExistsAtPath: downscriptNoMonitorPath]  ) {
                    downscriptPath = downscriptNoMonitorPath;
                } else if (  [gFileMgr fileExistsAtPath: deployNewDownscriptPath]  ) {
                    downscriptPath = deployNewDownscriptPath;
                } else {
                    downscriptPath = newDownscriptPath;
                }
                if (  [gFileMgr fileExistsAtPath: deployNewRoutePreDownscriptPath]  ) {
                    newRoutePreDownscriptPath = deployNewRoutePreDownscriptPath;
                }
            } else {
                if (  [gFileMgr fileExistsAtPath: deployUpscriptPath]  ) {
                    upscriptPath = deployUpscriptPath;
                } else if (  [gFileMgr fileExistsAtPath: upscriptPath]  ) {
                    ;
                } else if (  [gFileMgr fileExistsAtPath: deployNewUpscriptPath]  ) {
                    upscriptPath = deployNewUpscriptPath;
                } else {
                    upscriptPath = newUpscriptPath;
                }
                if (  [gFileMgr fileExistsAtPath: deployDownscriptPath]  ) {
                    downscriptPath = deployDownscriptPath;
                } else if (  [gFileMgr fileExistsAtPath: downscriptPath]  ) {
                    ;
                } else if (  [gFileMgr fileExistsAtPath: deployNewDownscriptPath]  ) {
                    downscriptPath = deployNewDownscriptPath;
                } else {
                    downscriptPath = newDownscriptPath;
                }
                if (  [gFileMgr fileExistsAtPath: deployNewRoutePreDownscriptPath]  ) {
                    newRoutePreDownscriptPath = deployNewRoutePreDownscriptPath;
                }
            }
        } else {
            if (  noMonitor  ) {
                if (  [gFileMgr fileExistsAtPath: upscriptNoMonitorPath]  ) {
                    upscriptPath = upscriptNoMonitorPath;
                } else {
                    upscriptPath = newUpscriptPath;
                }
                if (  [gFileMgr fileExistsAtPath: downscriptNoMonitorPath]  ) {
                    downscriptPath = downscriptNoMonitorPath;
                } else {
                    downscriptPath = newDownscriptPath;
                }
            } else {
                if (  [gFileMgr fileExistsAtPath: upscriptPath]  ) {
                    ;
                } else {
                    upscriptPath = newUpscriptPath;
                }
                if (  [gFileMgr fileExistsAtPath: downscriptPath]  ) {
                    ;
                } else {
                    downscriptPath = newDownscriptPath;
                }
            }

        }

        // BUT MAY OVERRIDE THE ABOVE if there are scripts in the .tblk
        if (  tblkPath  ) {
            NSString * tblkUpscriptPath              = [cdFolderPath stringByAppendingPathComponent: [NSString stringWithFormat: @"%@up.sh",                         scriptNumString]];
            NSString * tblkDownscriptPath            = [cdFolderPath stringByAppendingPathComponent: [NSString stringWithFormat: @"%@down.sh",                       scriptNumString]];
            NSString * tblkUpscriptNoMonitorPath     = [cdFolderPath stringByAppendingPathComponent: [NSString stringWithFormat: @"%@nomonitor.up.sh",               scriptNumString]];
            NSString * tblkDownscriptNoMonitorPath   = [cdFolderPath stringByAppendingPathComponent: [NSString stringWithFormat: @"%@nomonitor.down.sh",             scriptNumString]];
            NSString * tblkNewUpscriptPath           = [cdFolderPath stringByAppendingPathComponent: [NSString stringWithFormat: @"%@up.tunnelblick.sh",             scriptNumString]];
            NSString * tblkNewDownscriptPath         = [cdFolderPath stringByAppendingPathComponent: [NSString stringWithFormat: @"%@down.tunnelblick.sh",           scriptNumString]];
            NSString * tblkNewRoutePreDownscriptPath = [cdFolderPath stringByAppendingPathComponent: [NSString stringWithFormat: @"%@route-pre-down.tunnelblick.sh", scriptNumString]];

            if (  noMonitor  ) {
                if (  fileExistsForRootAtPath(tblkUpscriptNoMonitorPath)  ) {
                    upscriptPath = tblkUpscriptNoMonitorPath;
                } else if (  fileExistsForRootAtPath(tblkNewUpscriptPath)  ) {
                    upscriptPath = tblkNewUpscriptPath;
                }
                if (  fileExistsForRootAtPath(tblkDownscriptNoMonitorPath)  ) {
                    downscriptPath = tblkDownscriptNoMonitorPath;
                } else if (  fileExistsForRootAtPath(tblkNewDownscriptPath)  ) {
                    downscriptPath = tblkNewDownscriptPath;
                }
            } else {
                if (  fileExistsForRootAtPath(tblkUpscriptPath)  ) {
                    upscriptPath = tblkUpscriptPath;
                } else if (  fileExistsForRootAtPath(tblkNewUpscriptPath)  ) {
                    upscriptPath = tblkNewUpscriptPath;
                }
                if (  fileExistsForRootAtPath(tblkDownscriptPath)  ) {
                    downscriptPath = tblkDownscriptPath;
                } else if (  fileExistsForRootAtPath(tblkNewDownscriptPath)  ) {
                    downscriptPath = tblkNewDownscriptPath;
                }
            }
            if (  fileExistsForRootAtPath(tblkNewRoutePreDownscriptPath)  ) {
                newRoutePreDownscriptPath = tblkNewRoutePreDownscriptPath;
            }
        }

        // Process script options if scripts are "new" scripts
        NSMutableString * scriptOptions = [[[NSMutableString alloc] initWithCapacity: 16] autorelease];

        if (  (bitMask & OPENVPNSTART_ENABLE_IPV6_ON_TAP) != 0  ) {
            [scriptOptions appendString: @" -6"];   // TAP using DHCP only
        }

        if (  (bitMask & OPENVPNSTART_DISABLE_IPV6_ON_TUN) != 0  ) {
            [scriptOptions appendString: @" -9"];   // TUN only
        }

        if (  (bitMask & OPENVPNSTART_DISABLE_SECONDARY_NET_SERVICES) != 0  ) {
            [scriptOptions appendString: @" -x"];
        }

        if (  (bitMask & OPENVPNSTART_USE_TAP) != 0  ) {
            [scriptOptions appendString: @" -a"];   // TAP only
        }

        if (  (bitMask & OPENVPNSTART_WAIT_FOR_DHCP_IF_TAP) != 0  ) {
            [scriptOptions appendString: @" -b"];
        }

        if (  (bitMask & OPENVPNSTART_RESTORE_ON_DNS_RESET) != 0  ) {
            [scriptOptions appendString: @" -d"];
        }

        if (  (bitMask & OPENVPNSTART_FLUSH_DNS_CACHE) != 0  ) {
            [scriptOptions appendString: @" -f"];
        }

        if (  (bitMask & OPENVPNSTART_DISABLE_INTERNET_ACCESS) != 0  ) {
            [scriptOptions appendString: @" -k"];
        }

        if (  (bitMask & OPENVPNSTART_DISABLE_INTERNET_ACCESS_UNEXPECTED) != 0  ) {
            [scriptOptions appendString: @" -ku"];
        }

        if (  ((bitMask & OPENVPNSTART_EXTRA_LOGGING) != 0) && ((bitMask & OPENVPNSTART_DISABLE_LOGGING) == 0)  ) {
            [scriptOptions appendString: @" -l"];
        }

        if (  ! noMonitor  ) {
            [scriptOptions appendString: @" -m"];
        }

        if (  (bitMask & OPENVPNSTART_NO_DEFAULT_DOMAIN) != 0  ) {
            [scriptOptions appendString: @" -n"];
        }

        if (  (bitMask & OPENVPNSTART_OVERRIDE_MANUAL_NETWORK_SETTINGS) != 0  ) {
            [scriptOptions appendString: @" -o"];
        }

        if (  (bitMask & OPENVPNSTART_PREPEND_DOMAIN_NAME) != 0  ) {
            [scriptOptions appendString: @" -p"];
        }

        if (  (bitMask & OPENVPNSTART_RESET_PRIMARY_INTERFACE) != 0  ) {
            [scriptOptions appendString: @" -r"];
        }

        if (  (bitMask & OPENVPNSTART_RESET_PRIMARY_INTERFACE_UNEXPECTED) != 0  ) {
            [scriptOptions appendString: @" -ru"];
        }

        if (  (bitMask & OPENVPNSTART_RESTORE_ON_WINS_RESET) != 0  ) {
            [scriptOptions appendString: @" -w"];
        }

#ifdef TBDebug
        NSString * appPath = [[gResourcesPath stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
        [scriptOptions appendString: [@" -t" stringByAppendingString: appPath]];
#endif

        if (  [leasewatchOptions length] > 2  ) {
            [scriptOptions appendString: @" "];
            [scriptOptions appendString: leasewatchOptions];
        }

        NSString * upscriptCommand           = escaped(upscriptPath);   // Must escape these since they are the first part of a command line
        NSString * downscriptCommand         = escaped(downscriptPath);
        NSString * routePreDownscriptCommand = escaped(newRoutePreDownscriptPath);

        if (   scriptOptions
            && ( [scriptOptions length] != 0 )  ) {

            if (  [upscriptPath hasSuffix: @"tunnelblick.sh"]  ) {
                upscriptCommand   = [upscriptCommand   stringByAppendingString: scriptOptions];
            } else {
                Log(@"Warning: up script %@ is not new version; not using '%@' options", upscriptPath, scriptOptions);
            }

            if (  [downscriptPath hasSuffix: @"tunnelblick.sh"]  ) {
                downscriptCommand = [downscriptCommand stringByAppendingString: scriptOptions];
            } else {
                Log(@"Warning: down script %@ is not new version; not using '%@' options", downscriptPath, scriptOptions);
            }

            routePreDownscriptCommand = [routePreDownscriptCommand stringByAppendingString: scriptOptions];
        }

        if (   ([upscriptCommand length] > 199  )
            || ([downscriptCommand length] > 199  )) {
            Log(@"Warning: Path for up and/or down script is very long. OpenVPN truncates the command line that starts each script to 255 characters, which may cause problems. Examine the OpenVPN log in Tunnelblick's \"VPN Details...\" window carefully.");
        }

        NSString * upOrRouteUpOption = (  ((bitMask & OPENVPNSTART_USE_ROUTE_UP_NOT_UP) != 0)
                                        ? @"--route-up"
                                        : @"--up");
        if (  (useScripts & OPENVPNSTART_USE_SCRIPTS_USE_DOWN_ROOT) != 0  ) {
            [arguments addObjectsFromArray: [NSArray arrayWithObjects:
                                                 upOrRouteUpOption, upscriptCommand,
                                             @"--plugin", downRootPath, downscriptCommand,
                                             nil
                                            ]
            ];
        } else {
            [arguments addObjectsFromArray: [NSArray arrayWithObjects:
                                                 upOrRouteUpOption, upscriptCommand,
                                             @"--down", downscriptCommand,
                                             nil
                                            ]
            ];
        }

        if (  (bitMask & OPENVPNSTART_FORCE_DNS_UP_DOWN) != 0  ) {
            NSString * dnsUpDownPath = [[openvpnPath
                                         stringByDeletingLastPathComponent]
                                        stringByAppendingPathComponent: @"dns_updown_script.sh"];
            if (  [gFileMgr fileExistsAtPath: dnsUpDownPath]  ) {
                [arguments addObjectsFromArray: @[@"--dns-updown", [NSString stringWithFormat: @"'%@'", dnsUpDownPath]]];
                [arguments addObjectsFromArray: @[@"--dns-updown", @"force"]];
            } else {
                Log(@"Warning: 'Set DNS/WINS' is set to 'Set nameserver (OpenVPN)', but OpenVPN's dns_updown_script.sh is not included in this version of OpenVPN so Tunnelblick's 'Set nameserver' will be used instead");
            }
        }

        if (  fileExistsForRootAtPath(newRoutePreDownscriptPath)  ) {
            BOOL customRoutePreDownScript = ! [newRoutePreDownscriptPath isEqualToString: standardRoutePreDownscriptPath];

            if (  (useScripts & OPENVPNSTART_USE_SCRIPTS_USE_DOWN_ROOT) != 0  ) {
                if (  customRoutePreDownScript  ) {
                    Log(@"Warning: Tunnelblick is using 'openvpn-down-root.so', so the custom route-pre-down script will not"
                            " be executed as root unless the 'user' and 'group' options are removed from the OpenVPN configuration file.");
                } else {
                    if (   ((bitMask & OPENVPNSTART_DISABLE_INTERNET_ACCESS) != 0)
                        || ((bitMask & OPENVPNSTART_DISABLE_INTERNET_ACCESS_UNEXPECTED) != 0)  ) {
                        Log(@"Error: Tunnelblick is using 'openvpn-down-root.so', so 'Disable network access after disconnecting'"
                                " will not work because the 'route-pre-down script' will not be executed as root. Remove the 'user' and 'group' options"
                                " from the OpenVPN configuration file to allow 'Disable network access after disconnecting' to work.");
                        exitOpenvpnstart(-1);
                    } else {
                        Log(@"Warning: Tunnelblick is using 'openvpn-down-root.so', so the route-pre-down script will not be used."
                                " You can override this by providing a custom route-pre-down script (which may be a copy of Tunnelblick's standard"
                                " route-pre-down script) in a Tunnelblick VPN Configuration. However, that script will not be executed as root"
                                " unless the 'user' and 'group' options are removed from the OpenVPN configuration file. If the 'user' and 'group'"
                                " options are removed, then you don't need to use a custom route-pre-down script.");
                    }
                }
            } else {
                if (   customRoutePreDownScript
                    || ((bitMask & OPENVPNSTART_USE_TAP) != 0)
                    || ((bitMask & OPENVPNSTART_DISABLE_INTERNET_ACCESS) != 0)
                    || ((bitMask & OPENVPNSTART_DISABLE_INTERNET_ACCESS_UNEXPECTED) != 0)
                    ) {
                    [arguments addObjectsFromArray: [NSArray arrayWithObjects:
                                                         @"--route-pre-down", routePreDownscriptCommand,
                                                     nil
                                                    ]
                    ];
                }
            }
        }
    }

    if (  (bitMask & OPENVPNSTART_DISABLE_LOGGING) == 0  ) {
        createScriptLog(configFile, cfgLocCode); // Create a new script log
    }

    if (  tblkPath  ) {

        NSString * preConnectFolder = [tblkPath         stringByAppendingPathComponent: @"Contents/Resources"];
        NSString * preConnectPath   = [preConnectFolder stringByAppendingPathComponent: @"pre-connect.sh"];

        if (   fileExistsForRootAtPath(preConnectPath)  ) {
            exitIfNotRootWithPermissions(preConnectPath, PERMS_SECURED_ROOT_SCRIPT);

            Log(@"Executing pre-connect.sh in %@...", preConnectFolder);

            int result = runScriptAsRoot(preConnectPath, [NSArray array], PERMS_SECURED_ROOT_SCRIPT);

            Log(@"Status %d returned by pre-connect.sh in %@", result, preConnectFolder );

            if (  result != 0 ) {
                exitOpenvpnstart(-1);
            }
        }
    }

    // Unload foo.tun/tap iff we are loading the new net.tunnelblick.tun/tap and foo.tun/tap are loaded
    unsigned unloadMask  = 0;

    unsigned loadedKexts;

    becomeRoot(@"to run getLoadedKextsMask()");
    {

        loadedKexts = getLoadedKextsMask();

    }
    stopBeingRoot();

    if (  (bitMask & OPENVPNSTART_OUR_TAP_KEXT) != 0  ) {
        if (  (loadedKexts & OPENVPNSTART_FOO_TAP_KEXT) != 0  ) {
            unloadMask = OPENVPNSTART_FOO_TAP_KEXT;
        }
    }
    if (  (bitMask & OPENVPNSTART_OUR_TUN_KEXT) != 0  ) {
        if (  (loadedKexts & OPENVPNSTART_FOO_TUN_KEXT) != 0  ) {
            unloadMask = unloadMask | OPENVPNSTART_FOO_TUN_KEXT;
        }
    }
    if (  unloadMask != 0  ) {
        unloadKexts( unloadMask );
    }

    // Load the new net.tunnelblick.tun/tap if bitMask says to and they aren't already loaded
    unsigned loadMask = bitMask & (OPENVPNSTART_OUR_TAP_KEXT | OPENVPNSTART_OUR_TUN_KEXT);
    if (  (loadedKexts & OPENVPNSTART_OUR_TAP_KEXT) != 0   ) {
        loadMask = loadMask & ( ~ OPENVPNSTART_OUR_TAP_KEXT );
    }
    if (  (loadedKexts & OPENVPNSTART_OUR_TUN_KEXT) != 0  ) {
        loadMask = loadMask & ( ~ OPENVPNSTART_OUR_TUN_KEXT );
    }
    if (  loadMask != 0  ) {
        loadKexts(loadMask);
    }

    if (  tblkPath  ) {
        NSString * postTunTapFolder = [tblkPath         stringByAppendingPathComponent: @"Contents/Resources"];
        NSString * postTunTapPath   = [postTunTapFolder stringByAppendingPathComponent: @"post-tun-tap-load.sh"];

        if (  fileExistsForRootAtPath(postTunTapPath)  ) {
            exitIfNotRootWithPermissions(postTunTapPath, PERMS_SECURED_ROOT_SCRIPT);

            Log(@"Executing post-tun-tap-load.sh in %@...", postTunTapFolder);

            int result = runScriptAsRoot(postTunTapPath, [NSArray array], PERMS_SECURED_ROOT_SCRIPT);

            Log(@"Status %d returned by post-tun-tap-load.sh in %@", result, postTunTapFolder);

            if (  result != 0 ) {
                exitOpenvpnstart(-1);
            }
        }
    }

    int status;

    // If launching OpenVPN when the computer starts, delay until the Internet can be reached
    // Test for that by checking the reachability of the program update server (so rebranded versions check for their own update servers)
    if (   ((bitMask & OPENVPNSTART_NOT_WHEN_COMPUTER_STARTS) == 0)
        && ((bitMask & OPENVPNSTART_DO_NOT_WAIT_FOR_INTERNET) == 0)  ) {
        NSString * infoPlistPath = [[gResourcesPath stringByDeletingLastPathComponent] stringByAppendingPathComponent: @"Info.plist"];
        NSDictionary * infoPlist = [NSDictionary dictionaryWithContentsOfFile: infoPlistPath];
        NSString * feedURLString = [infoPlist objectForKey: @"SUFeedURL"];
        if (  feedURLString  ) {
            NSURL * feedURL = [NSURL URLWithString: feedURLString];
            NSString * host = [feedURL host];
            if (  host  ) {

                // Cap with nowAbsoluteNanoseconds so a backward wall-clock step does not extend the wait.
                uint64_t startTimeNanoseconds = nowAbsoluteNanoseconds();
                uint64_t timeoutNanoseconds = (uint64_t)(30.0 * 1.0e9);
                uint64_t endTimeNanoseconds = startTimeNanoseconds + timeoutNanoseconds;
                do {
                    SCNetworkReachabilityRef target = SCNetworkReachabilityCreateWithName(NULL, [host UTF8String]);
                    SCNetworkReachabilityFlags flags = 0;
                    BOOL canDetermineReachability = (  SCNetworkReachabilityGetFlags(target, &flags)
                                                     ? TRUE
                                                     : FALSE);

                    CFReleaseIfNotNULL(target);
                    if (   canDetermineReachability
                        && ((flags & kSCNetworkReachabilityFlagsReachable) != 0)
                        && ((flags & kSCNetworkReachabilityFlagsConnectionRequired) == 0)  ) {
                        Log(@"The Internet (host '%@') is reachable; flags = 0x%lx", host, (unsigned long)flags);
                        break;
                    }
                    if (  nowAbsoluteNanoseconds() > endTimeNanoseconds  ) {
                        Log(@"Timed out waiting for the Internet to be reachable");
                        break;
                    }
                    Log(@"Waiting for the Internet (host '%@') to become reachable (%@ determine reachability; flags = 0x%lx)...",
                        host, (canDetermineReachability ? @"Can" : @"Cannot"), (unsigned long)flags);
                    sleep(1);
                }
                while (  TRUE  );
            } else {
                Log(@"Not delaying until the Internet is available because the SUFeedURL ('%@') in Info.plist could not be parsed for a host", [feedURL absoluteString]);
            }
        } else {
            Log(@"Not delaying until the Internet is available because there is no Info.plist or there is no SUFeedURL entry in it");
        }
    }

    status = runAsRootWithConfigNameAndLocCodeAndManagementPasswordReturnOutput(openvpnPath, arguments, 0755, configFile, 0, managementPassword, nil, nil, 0.0, 0.0);

    NSMutableString * displayCmdLine = [NSMutableString stringWithFormat: @"     %@", openvpnPath];
    unsigned i;
    for (i=0; i<[arguments count]; i++) {
        NSString * arg = [arguments objectAtIndex: i];
        if (  [arg hasPrefix: @"--"]  ) {
            [displayCmdLine appendString: [NSString stringWithFormat: @"\n     %@", arg]];
        } else {
            [displayCmdLine appendString: [NSString stringWithFormat: @" %@", arg]];
        }
    }

    if (  status != 0  ) {
        NSString * logContents = @"";
        if (  (bitMask & OPENVPNSTART_DISABLE_LOGGING) == 0  ) {
            // Get the OpenVPN log contents and then delete both log files
            NSData * logData = [gFileMgr contentsAtPath: logPath];

            if (  logData  ) {
                logContents = [[[NSString alloc] initWithData: logData encoding: NSUTF8StringEncoding] autorelease];
                if (  ! logContents  ) {
                    logContents = @"(Could not decode log contents)";
                }
            }

            NSMutableString * tempMutableString = [[[@"\n" stringByAppendingString:(NSString *) logContents] mutableCopy] autorelease];
            [tempMutableString replaceOccurrencesOfString: @"\n" withString: @"\n     " options: 0 range: NSMakeRange(0, [tempMutableString length])];
            logContents = [NSString stringWithString: tempMutableString];

            deleteLogFiles(configFile, cfgLocCode);
        } else {
            logContents = @"(Logging was disabled)";
        }

        Log(@"OpenVPN returned with status %d, errno = %ld:\n"
                "     %s\n\n"
                "Command used to start OpenVPN (one argument per displayed line):\n"
                "%@\n"
                "Contents of the OpenVPN log:\n"
                "%@\n"
                "More details may be in the Console Log's \"All Messages\"",
                status, (long) errno, strerror(errno), displayCmdLine, logContents);

        return OPENVPNSTART_COULD_NOT_START_OPENVPN;

    } else {
        Log(@"OpenVPN started successfully.\nCommand used to start OpenVPN (one argument per displayed line):\n%@",
            displayCmdLine);
    }

    return 0;
}

//**************************************************************************************************************************
static BOOL configNameIsAcceptable(NSString *  cfgName,
                                   NSString ** reasonPtr) {

    // Returns NO and sets *reasonPtr (with a trailing LF) if the name is not acceptable.
    //
    // Mirrored by tunnelblickd's configNameIsAcceptable().
    //
    // KEEP IN SYNC WITH configNameIsAcceptable() in tunnelblickd.

    NSString * reason = nil;

    if (  cfgName.length == 0  ) {
        reason = @"Configuration name is empty\n";
    } else if (  cfgName.length > MAX_LENGTH_OF_DISPLAY_NAME  ) {
        reason = @"Configuration name is too long\n";
    } else {
        for (  NSUInteger i = 0; i < cfgName.length; i++  ) {
            unichar c = [cfgName characterAtIndex: i];
            if (   (c < 0x0020)
                || (c == 0x007F)  ) {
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

static void validateConfigName(NSString * name) {

    // Exits after logging an error if the name is not acceptable.

    NSString * reason = nil;
    if (  ! configNameIsAcceptable(name, &reason)  ) {
        Log(@"%@", reason);
        exitOpenvpnstart(-1);
	}
}

static void validatePort(unsigned port) {
    if (  port > 65535  ) {
        Log(@"port value of %u is too large", port);
        printUsageMessageAndExitOpenvpnstart();
    }
}

static void validateUseScripts(unsigned useScripts) {
    if (  useScripts & OPENVPNSTART_USE_SCRIPTS_RUN_SCRIPTS  ) {
        if (  useScripts > OPENVPNSTART_USE_SCRIPTS_MAX  ) {
            Log(@"useScripts value of %u is too large", useScripts);
            printUsageMessageAndExitOpenvpnstart();
        }
    } else {
        if (  useScripts & OPENVPNSTART_USE_SCRIPTS_USE_DOWN_ROOT  ) {
            Log(@"useScripts requests the use of openvpn-down-root.so but specifies no scripts should be used");
            printUsageMessageAndExitOpenvpnstart();
        }
    }
}

static void validateCfgLocCode(unsigned cfgLocCode) {

    switch (  cfgLocCode  ) {

        case CFG_LOC_PRIVATE:
            Log(@"cfgLocCode = private; private configurations are not allowed -- use the alternate location instead");
            exitOpenvpnstart(-1);
            break;

        case CFG_LOC_ALTERNATE:
            if (  gUidOfUser == 0  ) {
                Log(@"cfgLocCode = alternate but no user ID is available");
                exitOpenvpnstart(-1);
            }
            break;

        case CFG_LOC_DEPLOY:
            if (  ! [gFileMgr fileExistsAtPath: gDeployPath]  ) {
                Log(@"cfgLocCode = deployed but this is not a Deployed version of Tunnelblick");
                exitOpenvpnstart(-1);
            }
            break;

        case CFG_LOC_SHARED:
            break;

        default:
            Log(@"cfgLocCode %u is invalid", cfgLocCode);
            exitOpenvpnstart(-1);
            break;
    }
}

static void validateBitmask(unsigned bitMask) {
    if (   ((OPENVPNSTART_HIGHEST_BITMASK_BIT << 1) <= bitMask)
        || ((bitMask & OPENVPNSTART_UNUSED_1) == OPENVPNSTART_UNUSED_1)  ) {
        Log(@"bitMask value of %x has one or more bits set that are not used or it is too large; highest bitMask bit is %u", bitMask, OPENVPNSTART_HIGHEST_BITMASK_BIT);
        printUsageMessageAndExitOpenvpnstart();
    }
}

static void validateLeasewatchOptions(NSString * leasewatchOptions) {
    if (  [leasewatchOptions length] != 0  ) {
        if (  [leasewatchOptions hasPrefix: @"-i"]  ) {
            NSCharacterSet * optionCharacterSet = [NSCharacterSet characterSetWithCharactersInString: @"dasngw"];
            NSRange r = [[leasewatchOptions substringFromIndex: 2] rangeOfCharacterFromSet: [optionCharacterSet invertedSet]];
            if (  r.length != 0  ) {
                leasewatchOptions = nil;
            }
        } else if (  [leasewatchOptions hasPrefix: @"-p"]  ) {
            NSCharacterSet * optionCharacterSet = [NSCharacterSet characterSetWithCharactersInString: @"trdasngwDASNGW"];
            NSRange r = [[leasewatchOptions substringFromIndex: 2] rangeOfCharacterFromSet: [optionCharacterSet invertedSet]];
            if (  r.length != 0  ) {
                leasewatchOptions = nil;
            }
        } else {
            leasewatchOptions =nil;
        }
    } else {
        leasewatchOptions =nil;
    }

    if (  ! leasewatchOptions  ) {
        Log(@"Invalid leasewatchOptions");
        exitOpenvpnstart(-1);
    }
}

static void validateOpenvpnVersion(NSString * s) {

    if (  ! isSanitizedOpenvpnVersion(s)  ) {
        Log(@"the openvpnVersion argument may only contain a-z, A-Z, 0-9, periods, underscores, and hyphens");
        exitOpenvpnstart(-1);
    }
}

static NSString * validateEnvironment(void) {

	// Exits with error if any environment variable other than TMPDIR is not set to its expected value.
	// If TMPDIR is as expected, returns nil.
	// If TMPDIR is not as expected, sets TMPDIR to the path of a newly-created temporary directory and returns that directory's path.
	//								 (That directory and its contents must be deleted when it is no longer needed.)

#ifdef TBDebug
    return nil;
#else
	BOOL errorFound = FALSE;

	NSDictionary * env = [[NSProcessInfo processInfo] environment];

	// Check that the PATH starts with known system directories
	NSString * envPath = [env objectForKey:@"PATH"];
    if (  envPath  ) {
		if (  ! [envPath hasPrefix: STANDARD_PATH]  ) {
			Log(@"the PATH environment variable must start with '%@'; it is '%@'", STANDARD_PATH, envPath);
			errorFound = TRUE;
		}
	} else {
		Log(@"the PATH environment variable is missing; it must start with '%@'", STANDARD_PATH);
		errorFound = TRUE;
	}

	// Check some other environment variables for exact matches but allow them to be undefined
	NSDictionary * envVarsList = [NSDictionary dictionaryWithObjectsAndKeys:
								  NSUserName(),           @"USER",
								  NSUserName(),           @"LOGNAME",
								  NSHomeDirectory(),      @"HOME",
								  TOOL_PATH_FOR_BASH,     @"SHELL",
								  @"unix2003",            @"COMMAND_MODE",
								  nil];

	NSEnumerator * e = [envVarsList keyEnumerator];
	NSString * key;
	while (  (key = [e nextObject])  ) {
		NSString * valueInEnv = [env objectForKey: key];
		if (   valueInEnv  ) {
			NSString * goodValue = [envVarsList objectForKey: key];
			if (  ! [valueInEnv isEqualToString: goodValue]  ) {
				Log(@"If present, the %@ environment variable must be set to '%@'; it is '%@'", key, goodValue, valueInEnv);
				errorFound = TRUE;
			}
		}
	}

	// If the TMPDIR environment variable != NSTemporaryDirectory(), create a new subfolder of NSTemporaryDirectory() and set TMPDIR to that
	NSString * nstDir = NSTemporaryDirectory();
	NSString * oldDir = [env objectForKey: @"TMPDIR"];
	NSString * newDir = nil;
	if (  ! [nstDir isEqualToString: oldDir]  )  {
		newDir = newTemporaryDirectoryPathInTunnelblickHelper();
		const char * newDirC = [newDir fileSystemRepresentation];
		setenv("TMPDIR", newDirC, 1);
		const char * newDirAfterSetC = fileSystemRepresentationOrNULL([[[NSProcessInfo processInfo] environment] objectForKey: @"TMPDIR"]);
		if (  0 != strcmp(newDirC, newDirAfterSetC)  ) {
			Log(@"Failed to set the TMPDIR environment variable to\n'%@'\nIt is\n'%s'", newDir, newDirAfterSetC);
			errorFound = TRUE;
		}
	}

	if (  errorFound  ) {
		Log(@"Complete environment on entry to validateEnvironment() = %@", env.description);
		exitOpenvpnstart(-1);
	}

	return newDir;
#endif
}

//**************************************************************************************************************************
static void validateFilename(NSString * name) {

	if (  [name length] == 0  ) {
		Log(@"Filename is empty");
		exitOpenvpnstart(-1);
	}

	BOOL haveBadChar = FALSE;
	unsigned i;
	for (  i=0; i<[name length]; i++  ) {
		unichar c = [name characterAtIndex: i];
		if (   (c < 0x0020)
			|| (c == 0x007F)
			|| (c == 0x00FF)  ) {
			haveBadChar = TRUE;
			break;
		}
	}

	const char * nameC          = [name UTF8String];
	const char   badCharsC[]    = PROHIBITED_DISPLAY_NAME_CHARACTERS_INCLUDING_SLASH_CSTRING;

	if (   haveBadChar
		|| ( [name hasPrefix: @"."] )
		|| ( [name rangeOfString: @".."].length != 0)
		|| ( NULL != strpbrk(nameC, badCharsC) )
		) {
		Log(@"Filename has one or more prohibited characters or character sequences");
		exitOpenvpnstart(-1);
	}
}

static unsigned tunnelblick_helper_cvt_atou(const char *str, NSString * description) {

    char *endptr;
    errno = 0;
    unsigned long val = strtoul(str, &endptr, 10);

    // Check for conversion errors
    if (   (errno == ERANGE)
        || (val > UINT_MAX)
        || (*endptr != '\0')  ) {
        Log(@"Invalid %@ value: '%s'", description, str);
        exitOpenvpnstart(-1);
    }

    return (unsigned)val;
}

//**************************************************************************************************************************
int main(int argc, char * argv[]) {
    pool = [[NSAutoreleasePool alloc] init];

    // Tunnelblick starts this program one of the following two ways:
    //
    // This program is started by tunnelblickd: It is entered with uid = 0;   euid = <user-id>; gid = 0; egid = <group-id>
    //
    // where <user-id> and <group-id> are the user/group of the user who sent a request to tunnelblickd (possibly 0:0)
    //
    // This program may also be startd via 'sudo' in Terminal, in which chase uid = euid = gid = egid = 0.
    // If run via via 'sudo', this program may not run any subcommands that require access to the user's data (such as 'revertToShadow').
    //
    // We don't do anything with the group, but we manipulate the uid and euid to get access to protected files (as root).
    //
	// The uid and euid are set as follows in this program:
    //     When running as root:     uid == 0 and euid == 0
    //     When running as non-root: uid == 0 and euid == <user-id> (which may be 0, as noted above)

    uid_t originalUid  = getuid();	// Save user's uid, euid, short name, and home folder for later
    gid_t originalGid  = getgid();
    uid_t originalEuid = geteuid();
    gid_t originalEgid = getegid();

    if (  originalUid == 0  ) {
        // Started by tunnelblickd or 'sudo'
        gUidOfUser = originalEuid; // User's uid/gid or 0 if started by 'sudo'
        gGidOfUser = originalEgid;
    } else if (  originalEuid == 0  ) {
        gUidOfUser = originalUid;  // User's uid/gid
        gGidOfUser = originalGid;
    } else {
        Log(@"uid is not 0 and euid is not 0 --Tunnelblick has probably not been secured. Secure it by launching Tunnelblick.");
        exitOpenvpnstart(-1);
    }

    if (  originalEuid != 0  ) {
        gUserName = [NSUserName() copy];
        gUserHome = [NSHomeDirectory() copy];
    }

    gPendingRootCounter = 1;    // Set up as root initially
    if (  setuid(0) != 0  ) {
        Log(@"setuid(0) failed; Tunnelblick has probably not been secured. Secure it by launching Tunnelblick.");
    }


    stopBeingRoot();			// Stop being root

    gFileMgr = NSFileManager.defaultManager;

    gResourcesPath  = [NSBundle.mainBundle.bundlePath copy];
	gDeployPath = [[gResourcesPath stringByAppendingPathComponent: @"Deploy"] copy];

#ifndef TBDebug
    if (  ! [gResourcesPath isEqualToString: [L_AS_T_TB_APP stringByAppendingPathComponent: @"Contents/Resources"]]  ) {
        Log(@"Tunnelblick must be in /Applications (bundlePath = %@)", gResourcesPath);
        exitOpenvpnstart(-1);
		return -1; // Make analyzer happy
    }
    NSString * ourPath = [gResourcesPath stringByAppendingPathComponent: @"tunnelblick-helper"];
    if (  pathIsNotSecure(ourPath, PERMS_SECURED_EXECUTABLE)  ) {
        Log(@"tunnelblick-helper and the path to it have not been secured\n"
                "You must have installed Tunnelblick to use tunnelblick-helper");
        exitOpenvpnstart(-1);
    }
#endif

    gTemporaryDirectory = [validateEnvironment()
                           retain];

    // Process arguments

    BOOL	syntaxError	= TRUE;
    int     retCode = 0;

	// Verify that all arguments are valid UTF-8 strings
	int ix;
	for (  ix=0; ix<argc; ix++  ) {
		const char * arg = argv[ix];
		if (   (arg == NULL)
			|| ([NSString stringWithUTF8String: arg] == NULL)  ) {
			Log(@"Invalid argument #%d (0 = command; 1 = first actual argument)", ix);
			exitOpenvpnstart(-1);
			return -1; // Make analyzer happy
		}
	}

    if (  argc > 1  ) {
		char * command = argv[1];

        if (  strcmp(command, "checkSignature") == 0  ) {
            if (  argc == 2  ) {
                checkSignature();
                syntaxError = FALSE;
            }

        } else if ( strcmp(command, "compareShadowCopy") == 0 ) {
            if (argc == 3  ) {
                NSString* displayName = [NSString stringWithUTF8String:argv[2]];
                validateConfigName(displayName);
                compareShadowCopy(displayName);
                Log(@"Program error: compareShadowCopy() should not return! A syntax error is being forced.");
            }

        } else if ( strcmp(command, "connected") == 0) {
            if (argc == 4  ) {
                NSString * configName = [NSString stringWithUTF8String: argv[2]];
                unsigned   cfgLocCode =  tunnelblick_helper_cvt_atou(argv[3], @"cfgLogCode");
                validateConfigName(configName);
                validateCfgLocCode(cfgLocCode);
                retCode = runScript(@"connected.sh", configName, cfgLocCode);
                syntaxError = FALSE;
            }

        } else if ( strcmp(command, "copyUserItemToNewSecureItem") == 0 ) {
            if (argc == 3  ) {
                NSString * filePath = [NSString stringWithUTF8String:argv[2]];
                // copyUserItemToNewSecureItem() does its own validation of the path
                copyUserItemToNewSecureItem(filePath);
                syntaxError = FALSE;
            }

        } else if ( strcmp(command, "pathOfNewSecureItemFromXML") == 0 ) {
            if (argc == 3  ) {
                NSString * xml = [NSString stringWithUTF8String:argv[2]];
                pathOfNewSecureItemFromXML(xml);
                syntaxError = FALSE;
            }

        } else if ( strcmp(command, "pruneSecureTemporaryFolder") == 0 ) {
            if (argc == 2  ) {
                pruneSecureTemporaryFolder();
                syntaxError = FALSE;
            }

        } else if ( strcmp(command, "deleteLog") == 0 ) {
            if (argc == 4) {
                NSString* configFile = [NSString stringWithUTF8String:argv[2]];
                unsigned cfgLocCode = tunnelblick_helper_cvt_atou(argv[3], @"cfgLocCode");
                validateConfigName(configFile);
                if (  cfgLocCode == CFG_LOC_PRIVATE  ) {
                    cfgLocCode = CFG_LOC_ALTERNATE;
                }
                validateCfgLocCode(cfgLocCode);
                deleteLogFiles(configFile, cfgLocCode);
                syntaxError = FALSE;
            }

        } else if ( strcmp(command, "deleteLogs") == 0 ) {
            if (argc == 2) {
                deleteAllLogFiles();
                syntaxError = FALSE;
            }

        } else if (  strcmp(command, "down") == 0  ) {
            if (  argc == 5  ) {
                NSString* configName = [NSString stringWithUTF8String:argv[3]];
                unsigned cfgLocCode = tunnelblick_helper_cvt_atou(argv[4], @"cfgLocCode");
                validateConfigName(configName);
                if (  cfgLocCode == CFG_LOC_PRIVATE  ) {
                    cfgLocCode = CFG_LOC_ALTERNATE;
                }
                validateCfgLocCode(cfgLocCode);
                unsigned scriptNumber = atoi(argv[2]);
                runDownScript(scriptNumber, configName, cfgLocCode);
                syntaxError = FALSE;
            }

        } else if (  strcmp(command, "expectDisconnect") == 0  ) {
            if (  argc == 4  ) {
                unsigned int flag = tunnelblick_helper_cvt_atou(argv[2], @"flag");
                if (   (flag == 0)
                    || (flag == 1)  ) {
                    NSString * filename = [NSString stringWithUTF8String:argv[3]];
                    validateFilename(filename);
                    expectDisconnect(flag, filename);
                    syntaxError = FALSE;
                }
            }

        } else if (  (strcmp(command, "kill") == 0) && ALLOW_OPENVPNSTART_KILL  ) {
            if (argc == 3) {
                pid_t pid = (pid_t) atoi(argv[2]);
                killOneOpenvpn(pid);
                syntaxError = FALSE;
            }

        } else if (  (strcmp(command, "killall") == 0) && ALLOW_OPENVPNSTART_KILLALL  ) {
                if (  argc == 2  ) {
                    killAllOpenvpn();
                    syntaxError = FALSE;
                }

        } else if (  strcmp(command, "loadKexts") == 0  ) {
            if (  argc == 3  ) {
                unsigned int bitMask = tunnelblick_helper_cvt_atou(argv[2], @"bitMask");
                unsigned int kextMask = bitMask & ( ~ OPENVPNSTART_KEXTS_MASK_LOAD_DEFAULT);
                if (  kextMask <= OPENVPNSTART_KEXTS_MASK_LOAD_MAX  ) {
                    if (  kextMask == 0  ) {
                        kextMask = OPENVPNSTART_KEXTS_MASK_LOAD_DEFAULT;
                    }
                    loadKexts(kextMask);
                    syntaxError = FALSE;
                }
            }

        } else if ( strcmp(command, "postDisconnect") == 0) {
            if (argc == 4  ) {
                NSString * configName = [NSString stringWithUTF8String: argv[2]];
                unsigned   cfgLocCode =  tunnelblick_helper_cvt_atou(argv[3], @"cfgLogCode");
                validateConfigName(configName);
                validateCfgLocCode(cfgLocCode);
                retCode = runScript(@"post-disconnect.sh", configName, cfgLocCode);
                syntaxError = FALSE;
            }

        } else if ( strcmp(command, "preDisconnect") == 0) {
            if (argc == 4  ) {
                NSString * configName = [NSString stringWithUTF8String: argv[2]];
                unsigned   cfgLocCode =  tunnelblick_helper_cvt_atou(argv[3], @"cfgLogCode");
                validateConfigName(configName);
                validateCfgLocCode(cfgLocCode);
                retCode = runScript(@"pre-disconnect.sh", configName, cfgLocCode);
                syntaxError = FALSE;
            }

        } else if ( strcmp(command, "printSanitizedConfigurationFile") == 0 ) {
            if (argc == 4) {
                NSString* configFile = [NSString stringWithUTF8String:argv[2]];
                unsigned cfgLocCode = tunnelblick_helper_cvt_atou(argv[3], @"cfgLocCode");
                validateConfigName(configFile);
                if (  cfgLocCode == CFG_LOC_PRIVATE  ) {
                    cfgLocCode = CFG_LOC_ALTERNATE;
                }
                validateCfgLocCode(cfgLocCode);
                printSanitizedConfigurationFile(configFile, cfgLocCode);
                Log(@"Program error: printSanitizedConfigurationFile() should not return! A syntax error is being forced.");
            }

        } else if (  strcmp(command, "printTunnelblickKextPolicy") == 0  ) {
            if (  argc == 2  ) {
                printTunnelblickKextPolicy();
                syntaxError = FALSE;
            }

        } else if (  strcmp(command, "re-enable-network-services") == 0  ) {
            if (  argc == 2  ) {
                runReenableNetworkServices();
                syntaxError = FALSE;
            }

        } else if ( strcmp(command, "reconnecting") == 0) {
            if (argc == 4  ) {
                NSString * configName = [NSString stringWithUTF8String: argv[2]];
                unsigned   cfgLocCode =  tunnelblick_helper_cvt_atou(argv[3], @"cfgLogCode");
                validateConfigName(configName);
                validateCfgLocCode(cfgLocCode);
                retCode = runScript(@"reconnecting.sh", configName, cfgLocCode);
                syntaxError = FALSE;
            }

        } else if ( strcmp(command, "revertToShadow") == 0 ) {
            if (argc == 3  ) {
                NSString* fileName = [NSString stringWithUTF8String:argv[2]];
                validateConfigName(fileName);
                revertToShadow(fileName);
                Log(@"Program error: revertToShadow() should not return! A syntax error is being forced.");
            }

        } else if (  strcmp(command, "route-pre-down") == 0  ) {
            if (  argc == 5 ) {
                unsigned flags = tunnelblick_helper_cvt_atou(argv[2], @"flags");
                if (  flags < 4  ) {
                    BOOL kOption  = (flags & 1) != 0;
                    BOOL kuOption = (flags & 2) != 0;
                    NSString* configName = [NSString stringWithUTF8String:argv[3]];
                    unsigned cfgLocCode = tunnelblick_helper_cvt_atou(argv[4], @"cfgLocCode");
                    validateConfigName(configName);
                    if (  cfgLocCode == CFG_LOC_PRIVATE  ) {
                        cfgLocCode = CFG_LOC_ALTERNATE;
                    }
                    validateCfgLocCode(cfgLocCode);
                    runRoutePreDownScript(kOption, kuOption, configName, cfgLocCode);
                    syntaxError = FALSE;
                }
            }

        } else if ( strcmp(command, "safeDelete") == 0 ) {
            if (argc == 3  ) {
                NSString* name = [NSString stringWithUTF8String:argv[2]];
                validateConfigName(name);
                safeDelete(name);
                Log(@"Program error: safeDelete() should not return! A syntax error is being forced.");
            }

        } else if ( strcmp(command, "safeRename") == 0 ) {
            if (argc == 4  ) {
                NSString* oldName = [NSString stringWithUTF8String:argv[2]];
                NSString* newName = [NSString stringWithUTF8String:argv[3]];
                validateConfigName(oldName);
                validateConfigName(newName);
                safeRename(oldName, newName);
                Log(@"Program error: safeRename() should not return! A syntax error is being forced.");
            }

        } else if ( strcmp(command, "safeUpdate") == 0 ) {
            if (argc == 4  ) {
                NSString* sourcePath = [NSString stringWithUTF8String:argv[2]];
                NSString* targetPath = [NSString stringWithUTF8String:argv[3]];
                safeUpdate(sourcePath, targetPath, YES);
                Log(@"Program error: safeUpdate() should not return! A syntax error is being forced.");
            }

        } else if ( strcmp(command, "safeUpdateTest") == 0 ) {
            if (argc == 4  ) {
                NSString* sourcePath = [NSString stringWithUTF8String:argv[2]];
                NSString* targetPath = [NSString stringWithUTF8String:argv[3]];
                safeUpdate(sourcePath, targetPath, NO);
                Log(@"Program error: safeUpdateTest() should not return! A syntax error is being forced.");
            }

        } else if (  strcmp(command, "scriptStatusForTblk") == 0  ) {
            if (  argc == 3  ) {
                NSString * filePath = [NSString stringWithUTF8String:argv[2]];
                scriptStatusForTblk(filePath);
                // scriptStatusForTblk() should never return (it does exitOpenvpnstart() with its own exit codes)
                // but just in case, we force a syntax error by NOT setting syntaxError FALSE
                syntaxError = FALSE;
            }

        } else if (  strcmp(command, "shuttingDownComputer") == 0  ) {
            if (  argc == 2  ) {
                shuttingDownComputer();
                syntaxError = FALSE;
            }

        } else if (  strcmp(command, "test") == 0  ) {
            if (  argc == 2  ) {
				syntaxError = FALSE;
			}

		} else if ( strcmp(command, "unloadKexts") == 0 ) {
			if (  argc == 2  ) {
                unloadKexts(OPENVPNSTART_KEXTS_MASK_UNLOAD_DEFAULT);
				syntaxError = FALSE;
            } else if (  argc == 3  ) {
                unsigned int kextMask = tunnelblick_helper_cvt_atou(argv[2], @"kext mask");
                if (  kextMask <= OPENVPNSTART_KEXTS_MASK_UNLOAD_MAX  ) {
                    if (  kextMask == 0  ) {
                        kextMask = OPENVPNSTART_KEXTS_MASK_UNLOAD_DEFAULT;
                    }
                    unloadKexts(kextMask);
                    syntaxError = FALSE;
                }
			}

        } else if ( strcmp(command, "updateTunnelblickApp") == 0) {
            // updateTunnelblickApp validates its own arguments
            retCode = updateTunnelblickApp(argc, argv);
            syntaxError = FALSE;

		} else if( strcmp(command, "start") == 0 ) {

            NSString * configFile = nil;
            unsigned   port = 0;
            unsigned   useScripts = 0;
            BOOL       skipScrSec = FALSE;
            unsigned   cfgLocCode = 0;
            BOOL       noMonitor  = FALSE;
            unsigned   bitMask = OPENVPNSTART_KEXTS_MASK_LOAD_DEFAULT;
            NSString * leasewatchOptions = @"-i";
            NSString * openvpnVersion = @"";
            NSString * managementPassword = @"";

			if (  (argc > 3) && (argc <= OPENVPNSTART_MAX_ARGC)  ) {

                configFile = stringFromUTF8CString(argv[2]);
                if (                 (strlen(argv[ 3]) <  6)                          ) port = tunnelblick_helper_cvt_atou(argv[3], @"port");
                if (  (argc >  4) && (strlen(argv[ 4]) <  6)                          ) useScripts = tunnelblick_helper_cvt_atou(argv[4], @"useScripts");
                if (  (argc >  5) && (strlen(argv[ 5]) <  6) && (atoi(argv[5]) == 1)  ) skipScrSec = TRUE;
                if (  (argc >  6) && (strlen(argv[ 6]) <  6)                          ) cfgLocCode = tunnelblick_helper_cvt_atou(argv[6], @"cfgLocCode");
                if (  (argc >  7) && (strlen(argv[ 7]) <  6) && (atoi(argv[7]) == 1)  ) noMonitor  = TRUE;
                if (  (argc >  8) && (strlen(argv[ 8]) < 10)                          ) bitMask = tunnelblick_helper_cvt_atou(argv[8], @"bitMask");
                if (  (argc >  9) && (strlen(argv[ 9]) < 16)                          ) leasewatchOptions  = stringFromUTF8CString(argv[9]);
                if (  (argc > 10) && (strlen(argv[10]) < 128)                         ) openvpnVersion     = stringFromUTF8CString(argv[10]);
                if (  (argc > 11) && (strlen(argv[11]) < 128)                         ) managementPassword = stringFromUTF8CString(argv[11]);

                validateConfigName(configFile);
                validatePort(port);
                validateUseScripts(useScripts);
                validateCfgLocCode(cfgLocCode);
                validateBitmask(bitMask);
                validateLeasewatchOptions(leasewatchOptions);
                validateOpenvpnVersion(openvpnVersion);

                gStartArgs = [[NSString stringWithFormat: @"%u_%u_%u_%u_%u", useScripts, skipScrSec, cfgLocCode, noMonitor, bitMask]
                              retain];

                // Try to start OpenVPN.
                //
                // Retry up to 5 times IF OpenVPN fails and openvpnstart is not using the GUI.
                //
                // If the failure was caused by a race condition with several processes detecting the same free port and then trying to use it,
                // retrying should solve the problem because it will:
                //          (1) get a different free port (because the port that failed to bind is in use); and
                //          (2) be unlikely to try to find a free port at the same time as another process because of the random delay.
                //
                // If the problem is caused by some other transient difficulty, retrying may solve that problem, too.

                unsigned i;
                for (  i=0; i<5; i++  ) {

                    if (  i != 0  ) {
                        // Delay for a random time of up to 1.0 seconds.
                        uint32_t randomDelayMicroseconds = arc4random_uniform(1.0e6);
                        Log(@"Trying to start OpenVPN again, after a delay of %lu microseconds...",
                                (unsigned long) randomDelayMicroseconds);

                        usleep(randomDelayMicroseconds);
                    }

                    retCode = startVPN(configFile,
                                       port,
                                       useScripts,
                                       skipScrSec,
                                       cfgLocCode,
                                       noMonitor,
                                       bitMask,
                                       leasewatchOptions,
                                       openvpnVersion,
                                       managementPassword);

                    if (   (retCode == 0)               // If succeeded, return indicating that success
                        || ((bitMask & OPENVPNSTART_NOT_WHEN_COMPUTER_STARTS) != 0)  ) {// If failed and are using the GUI, return the failure
                        break;
                    }

                    //                                  // Otherwise (failed and started at system start without a GUI), try again up to 10 times
                }

                syntaxError = FALSE;
            }
        }
    }

	if (syntaxError) {
        printUsageMessageAndExitOpenvpnstart();
	}

	exitOpenvpnstart(retCode);
}
