/*
 * Copyright (c) 2010, 2011, 2012 Jonathan K. Bullard. All rights reserved.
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

//*************************************************************************************************
//
// Tunnelblick was written using many NSFileManager methods that were deprecated in 10.5.
// Such invocations have been changed to instead invoke the methods implemented here.
// (Isolating the deprecated calls in one place should make changes easier to implement.)
//
// In the code below, we use 10.5 methods if they are available, otherwise we use 10.4 methods.
// (If neither are available, we put an entry in the log and return negative results.)

#import "NSFileManager+TB.h"

#import <sys/attr.h>
#import <sys/param.h>
#import <sys/stat.h>
#import <unistd.h>

#import "defines.h"

void appendLog(NSString * errMsg);

@implementation NSFileManager (TB)

-(BOOL) tbChangeFileAttributes: (NSDictionary *) attributes
                        atPath: (NSString * )    path {

    NSError * err = nil;
    if (  ! [self setAttributes: attributes ofItemAtPath: path error: &err]  ) {
        NSString * errMsg = [NSString stringWithFormat:
                             @"Error returned from setAttributes: %@ ofItemAtPath: '%@'; Error was %@; stack trace: %@",
                             attributes, path, err, NSThread.callStackSymbols];
        appendLog(errMsg);
        return NO;
    }

    return YES;
}

-(BOOL) tbCreateDirectoryAtPath: (NSString *)     path
    withIntermediateDirectories: (BOOL)           withIntermediateDirectories
                     attributes: (NSDictionary *) attributes {

    NSError * err = nil;
    if (  ! [self createDirectoryAtPath: path withIntermediateDirectories: withIntermediateDirectories attributes: attributes error: &err]  ) {
        NSString * errMsg = [NSString stringWithFormat:
                             @"Error returned from createDirectoryAtPath: '%@' withIntermediateDirectories: %s attributes: %@; Error was %@; stack trace: %@",
                             path, ( withIntermediateDirectories ? "YES" : "NO" ), attributes, err, NSThread.callStackSymbols];
        appendLog(errMsg);
        return NO;
    }

    return YES;
}

-(BOOL) tbCreateSymbolicLinkAtPath: (NSString *) path
                       pathContent: (NSString *) otherPath {

    NSError * err = nil;
    if (  ! [self createSymbolicLinkAtPath: path withDestinationPath: otherPath error: &err]  ) {
        NSString * errMsg = [NSString stringWithFormat:
                             @"Error returned from createSymbolicLinkAtPath: '%@' withDestinationPath: '%@'; Error was %@; stack trace: %@",
                             path, otherPath, err, NSThread.callStackSymbols];
        appendLog(errMsg);
        return NO;
    }

    return YES;
}

-(NSArray *) tbDirectoryContentsAtPath:(NSString *) path {

    NSError * err = nil;
    NSArray * answer = [self contentsOfDirectoryAtPath:path error: &err];
    if (  ! answer  ) {
        NSString * errMsg = [NSString stringWithFormat:
                             @"Error returned from contentsOfDirectoryAtPath: '%@'; Error was %@; stack trace: %@",
                             path, err, NSThread.callStackSymbols];
        appendLog(errMsg);
    }

    return answer;
}

-(NSDictionary *) tbFileAttributesAtPath: (NSString *) path
                            traverseLink: (BOOL)       flag {

    NSError * err = nil;
    NSDictionary * attributes = [self attributesOfItemAtPath:path error: &err];
    if (  ! attributes  ) {
        NSString * errMsg = [NSString stringWithFormat:
                             @"Error returned from attributesOfItemAtPath: '%@';\nError was %@; stack trace: %@",
                             path, err, NSThread.callStackSymbols];
        appendLog(errMsg);
        return nil;
    }

    unsigned int counter = 0;
    NSString * realPath = nil;
    NSString * newPath  = [[path copy] autorelease];
    while (   flag
           && ( counter++ < 10 )
           && [[attributes objectForKey: NSFileType] isEqualToString: NSFileTypeSymbolicLink] ) {
        realPath = [self tbPathContentOfSymbolicLinkAtPath: newPath];
        if (  ! realPath  ) {
            return nil;
        }
        if (  ! [realPath hasPrefix: @"/"]  ) {
            realPath = [[newPath stringByDeletingLastPathComponent] stringByAppendingPathComponent: realPath];
        }
        attributes = [self attributesOfItemAtPath:realPath error: &err];
        if (  ! attributes  ) {
            NSString * errMsg = [NSString stringWithFormat:
                                 @"Error returned from attributesOfItemAtPath: '%@';\nOriginal path was' %@'\nLatest path = '%@';\nError was %@; stack trace: %@",
                                 realPath, path, newPath, err, NSThread.callStackSymbols];
            appendLog(errMsg);
            return nil;
        }

        newPath = [[realPath copy] autorelease];
    }

    if (  counter >= 10  ) {
        NSString * errMsg = [NSString stringWithFormat:
                             @"tbFileAttributesAtPath detected a symlink loop.\nOriginal path was '%@'\nLast \"Real\" path was '%@', attributes = %@; stack trace: %@",
                             path, realPath, attributes, NSThread.callStackSymbols];
        appendLog(errMsg);
    }

    return attributes;
}

-(BOOL) tbMovePath: (NSString *) source
            toPath: (NSString *) destination
           handler: (id)         handler {

    (void) handler;

    NSError * err = nil;
    if (  ! [self moveItemAtPath: source toPath: destination error: &err]  ) {
        NSString * errMsg = [NSString stringWithFormat:
                             @"Error returned from moveItemAtPath: '%@' toPath: '%@'; Error was %@; stack trace: %@",
                             source, destination, err, NSThread.callStackSymbols];
        appendLog(errMsg);
        return NO;
    }

    return YES;
}

-(BOOL) tbCopyPath: (NSString *) source
            toPath: (NSString *) destination
           handler: (id)         handler {

    (void) handler;

    NSError * err = nil;
    if (  ! [self copyItemAtPath:source toPath:destination error: &err]  ) {
        NSString * errMsg = [NSString stringWithFormat:
                             @"Error returned from copyItemAtPath: '%@' toPath: '%@'; Error was %@; stack trace: %@",
                             source, destination, err, NSThread.callStackSymbols];
        appendLog(errMsg);
        return NO;
    }

    return YES;
}

-(BOOL) tbRemoveSecureFileAtPathIfItExists: (NSString *) path {

    const char * pathC = [path fileSystemRepresentation];

    struct stat status;

    if (  lstat(pathC, &status) != 0  ) {
        if (  errno == ENOENT  ) {
            return YES;
        }
        appendLog([NSString stringWithFormat: @"lstat() failed with error %d ('%s') for %@; stack trace: %@", errno, strerror(errno), path, NSThread.callStackSymbols]);
        return NO;
    }

    if (  status.st_nlink != 1  ) {
        appendLog([NSString stringWithFormat: @"Multiple (%u) hard links for %@; stack trace: %@", status.st_nlink, path, NSThread.callStackSymbols]);
        return NO;
    }

    if (  0 != unlink(pathC)  ) {
        appendLog([NSString stringWithFormat: @"unlink() failed with error %d ('%s') for path %@; stack trace: %@", errno, strerror(errno), path, NSThread.callStackSymbols]);
        return NO;
    }

    return YES;
}

-(BOOL) tbVerifyFileOwnedByRootWheelIfItExistsAtPath: (NSString *) path {

    const char * pathC = [path fileSystemRepresentation];

    struct stat status;

    if (  lstat(pathC, &status) != 0  ) {
        if (  errno == ENOENT  ) {
            return YES;
        }
        appendLog([NSString stringWithFormat: @"lstat() failed with error %d ('%s') for %@; stack trace: %@", errno, strerror(errno), path, NSThread.callStackSymbols]);
        return NO;
    }

    if (  (status.st_mode & S_IFMT) !=  S_IFREG  ) {
        appendLog([NSString stringWithFormat: @"Not a regular file: %@; stack trace: %@", path, NSThread.callStackSymbols]);
        return NO;
    }

    if (   (status.st_uid != 0)
        || (status.st_gid != 0)  ) {
        appendLog([NSString stringWithFormat: @"Owned by %u:%u, not root:wheel: %@; stack trace: %@", status.st_uid, status.st_gid, path, NSThread.callStackSymbols]);
        return NO;
    }

    return YES;
}

-(BOOL)         tbCopyFileAtPath: (NSString *) source
                          toPath: (NSString *) destination
 ownedByRootWheelWithPermissions: (mode_t)     permissions {

    // Must be invoked as root.
    //
    // Invoker must guarantee:
    //
    //  * If file exists, the file must be owned by root:wheel and not have write permission
    //    for group or other.
    //
    //  * All parent folders of path must be owned by root:wheel or root:admin
    //    and not have write permission for other. (If not, an existing file's ownership
    //    could be changed)
    //
    // These restrictions are needed because we want the file's new contents to have the
    // specified ownership **at all times**:
    //
    //  * If the destination file doesn't exist, open() will create it with the current owner, so
    //    the invoking process must be running as root.
    //
    //  * If the destination file exists, open() will keep its existing owner even when it is
    //    being overwritten, so any existing file must be owned by root:wheel (or root:admin).
    //
    //    To guarantee that the file remains owned by root:wheel (or root:admin), the file's
    //    parent folders must not allow "other" to write. (Write permissions on a parent
    //    folder could rename the file and create a new file with the file's original name.)

    // Nothing owned by root:wheel should be writable by group or other!
    if (  permissions != (permissions & 0755)  ) {
        Log(@"Invalid permissions 0%3o (cannot allow write by group or other) in tbCopyFilePath to '%@'; stack trace: %@",
            permissions, source, NSThread.callStackSymbols);
        return NO;
    }

    const char * destinationC = [destination fileSystemRepresentation];

    NSError * err;

    // Get the data

    NSMutableData * data = [[NSMutableData alloc] initWithContentsOfFile: source
                                                                 options: 0
                                                                   error: &err];
    if (  ! data  ) {
        Log(@"Error returned from dataWithContentsOfFile: '%@'; Error was %@; stack trace: %@",
            source, err, NSThread.callStackSymbols);
        return NO;
    }

    // Write out the data

    int filedes = open(destinationC, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0700 );
    if (  filedes == -1  ) {
        [data release]; data = nil;
        Log(@"Error returned from open: '%s'; Error was %d (%s); stack trace: %@",
            destinationC, errno, strerror(errno), NSThread.callStackSymbols);
        return NO;
    }

    NSUInteger length = [data length];
    const void * bytes = [data bytes];

    ssize_t written = write(filedes, bytes, length);

    [data release]; data = nil;

    if (  (written < 0)  ) {
        Log(@"Error returned from write: '%s'; expected to write %lu bytes but wrote %ld bytes; stack trace: %@",
            destinationC, length, written, NSThread.callStackSymbols);
        if (  close(filedes) != 0  ) {
            Log(@"Error returned from close: '%s'; Error was %d (%s)",
                destinationC, errno, strerror(errno));
        }
        return NO;
    }
    if (  (NSUInteger)written != length  ) {
        Log(@"Error returned from write: '%s'; expected to write %ld bytes but wrote %ld bytes; stack trace: %@",
            destinationC, length, written, NSThread.callStackSymbols);
        if (  close(filedes) != 0  ) {
            Log(@"Error returned from close: '%s'; Error was %d (%s)",
                destinationC, errno, strerror(errno));
        }
        return NO;
    }


    if (  close(filedes) != 0  ) {
        Log(@"Error returned from close: '%s'; Error was %d (%s); stack trace: %@",
            destinationC, errno, strerror(errno), NSThread.callStackSymbols);
        return NO;
    }

    // Set ownership and permissions.
    //
    // root:wheel can't lchmod() to get anything other than 0_55 or 0_00 permissions (e.g. 0_44).
    // So because the desired ownership is root:wheel,
    //    if the desired permissions are not 0_55 or 0_00,
    //    then we change the ownership to root:admin, change the permissions, then change the ownership to root:wheel
    //    else we just change the ownership to root:wheel and change the permissions.

    gid_t intermediate_gid = (   (   (0000 == (permissions & 0077))
                                  || (0055 == (permissions & 0077)))
                              ? 0
                              : ADMIN_GROUP_ID);

    if (  lchown(destinationC, 0, intermediate_gid) != 0  ) {
        Log(@"Error %d (%s) returned from lchown('%s', 0, %d); stack trace: %@",
            errno, strerror(errno), destinationC, intermediate_gid, NSThread.callStackSymbols);
        return NO;
    }

    if (  lchmod(destinationC, permissions) != 0  ) {
        Log(@"Error %d (%s) returned from lchmod('%s',0%3o); stack trace: %@",
            errno, strerror(errno), destinationC, permissions, NSThread.callStackSymbols);
        return NO;
    }

    if (  0 != intermediate_gid  ) {
        if (  lchown(destinationC, 0, 0) != 0  ) {
            Log(@"Error %d (%s) returned from lchown('%s', 0, 0); stack trace: %@",
                errno, strerror(errno), destinationC, NSThread.callStackSymbols);
            return NO;
        }
    }

    return YES;
}

-(BOOL)    tbCopyItemAtPath: (NSString *) sourcePath
 toBeOwnedByRootWheelAtPath: (NSString *) targetPath {

    // Copy source path to a temporary path, set ownership, verify copy is identical, and rename temporary path to target path

    NSString * tempDir = self.freshTemporaryDirectoryPath;

    NSString * tempTarget = [tempDir stringByAppendingPathComponent: targetPath.lastPathComponent];

    NSError * err;
    if (  ! [self copyItemAtPath: sourcePath toPath: tempTarget error: &err]) {
        appendLog([NSString stringWithFormat:
                   @"Error copying '%@' to '%@': %@", sourcePath, tempTarget, err]);
        return FALSE;
    }

    if (  !  [self setOwnershipOfItemAtPath: tempTarget owner: 0 group: 0 recursively: YES]  ) {
        return NO;
    }

    if (  ! [self contentsEqualAtPath: sourcePath andPath: tempTarget]  ) {
        appendLog([NSString stringWithFormat:
                   @"Contents not equal after copy and set ownership: '%@' and '%@'",
                   sourcePath, tempTarget]);
        return NO;
    }

    if (  ! [self tbForceRenamePath: tempTarget toPath: targetPath]) {
        return NO;
    }

    if (  ! [self removeItemAtPath: tempDir error: &err]  ) {
        appendLog([NSString stringWithFormat:
                   @"Error deleting '%@': %@", tempDir, err]);
        return FALSE;
    }

    return YES;
}

-(BOOL) tbRemoveFileAtPath: (NSString *) path
                   handler: (id) handler {

    (void) handler;

    NSError * err = nil;
    if (  ! [self removeItemAtPath:path error: &err]  ) {
        NSString * errMsg = [NSString stringWithFormat:
                             @"Error returned from removeItemAtPath: '%@'; Error was %@; stack trace: %@",
                             path, err, NSThread.callStackSymbols];
        appendLog(errMsg);
        return NO;
    }

    return YES;
}

-(BOOL) tbRemovePathIfItExists: (NSString *) path {

    if (  [self fileExistsAtPath: path]  ) {
        NSError * err = nil;
        if (  ! [self removeItemAtPath: path error: &err]  ) {
            NSString * errMsg = [NSString stringWithFormat:
                                 @"remove '%@' failed; error was '%@'; stack trace: %@",
                                 path, err, NSThread.callStackSymbols];
            appendLog(errMsg);
            return NO;
        }
    }

    return YES;
}

-(BOOL) tbReplaceItemAtPath: (NSString *) targetPath
      withCopyOfItemAtPath: (NSString *) sourcePath {

    // Copy to a sibling, then swap (or rename if the target is missing). A failed copy
    // leaves the live target in place. rename() cannot replace a non-empty directory.

    NSError * err = nil;
    NSString * parent = [targetPath stringByDeletingLastPathComponent];
    NSString * tempPath = [parent stringByAppendingPathComponent: [NSUUID UUID].UUIDString];

    if (  ! [self copyItemAtPath: sourcePath toPath: tempPath error: &err]  ) {
        appendLog([NSString stringWithFormat:
                   @"Error copying '%@' to '%@': %@", sourcePath, tempPath, err]);
        [self tbRemovePathIfItExists: tempPath];
        return NO;
    }

    if (  ! [self fileExistsAtPath: targetPath]  ) {
        if (  0 != rename([tempPath fileSystemRepresentation], [targetPath fileSystemRepresentation])  ) {
            appendLog([NSString stringWithFormat:
                       @"rename('%@','%@') failed; errno = %ld; error was '%s'",
                       tempPath, targetPath, (long)errno, strerror(errno)]);
            [self tbRemovePathIfItExists: tempPath];
            return NO;
        }
        return YES;
    }

    if (  0 != renamex_np([tempPath fileSystemRepresentation],
                          [targetPath fileSystemRepresentation],
                          RENAME_SWAP)  ) {
        appendLog([NSString stringWithFormat:
                   @"renamex_np(SWAP) failed; errno = %ld; error was '%s'; from '%@' to '%@'",
                   (long)errno, strerror(errno), tempPath, targetPath]);
        [self tbRemovePathIfItExists: tempPath];
        return NO;
    }

    if (  ! [self tbRemovePathIfItExists: tempPath]  ) {
        appendLog([NSString stringWithFormat:
                   @"Replaced '%@' but could not delete the previous item at '%@'",
                   targetPath, tempPath]);
    }

    return YES;
}

-(BOOL) tbForceRenamePath: (NSString *) sourcePath
                   toPath: (NSString *) targetPath {

    if (  ! [self tbRemovePathIfItExists: targetPath]  ) {
        return NO;
    }

    int status = rename([sourcePath fileSystemRepresentation], [targetPath fileSystemRepresentation]);
    if (  status != 0  ) {
        NSString * errMsg = [NSString stringWithFormat:
                             @"rename('%@','%@') failed; status = %ld; errno = %ld; error was '%s'; stack trace: %@",
                             sourcePath, targetPath, (long)status, (long)errno, strerror(errno), NSThread.callStackSymbols];
        appendLog(errMsg);
        return NO;
    }

    return YES;
}

-(BOOL) tbForceMovePath: (NSString *) sourcePath
                 toPath: (NSString *) targetPath {

    if (  ! [self tbRemovePathIfItExists: targetPath]  ) {
        return NO;
    }

    return [self tbMovePath: sourcePath toPath: targetPath handler: nil];
}

-(NSString *) tbPathContentOfSymbolicLinkAtPath: (NSString *) path {

    NSError * err = nil;
    NSString * answer = [self destinationOfSymbolicLinkAtPath:path error: &err];
    if (  ! answer  ) {
        NSString * errMsg = [NSString stringWithFormat:
                             @"Error returned from destinationOfSymbolicLinkAtPath: '%@'; Error was %@; stack trace: %@",
                             path, err, NSThread.callStackSymbols];
        appendLog(errMsg);
    }

    return answer;
}

-(NSString *) freshTemporaryDirectoryPath {

    //**********************************************************************************************
    // Start of code for creating a temporary directory from http://cocoawithlove.com/2009/07/temporary-files-and-folders-in-cocoa.html
    // Modified to check for malloc returning NULL, use strlcpy, and use more readable length for stringWithFileSystemRepresentation

    NSString   * tempDirectoryTemplate = [NSTemporaryDirectory() stringByAppendingPathComponent: @"net.tunnelblick.tunnelblick-XXXXXX"];
    const char * tempDirectoryTemplateCString = tempDirectoryTemplate.fileSystemRepresentation;

    size_t bufferLength = strlen(tempDirectoryTemplateCString) + 1;
    char * tempDirectoryNameCString = (char *) malloc( bufferLength );
    if (  ! tempDirectoryNameCString  ) {
        appendLog(@"Unable to allocate memory for a temporary directory name");
        exit(-1);
    }

    strlcpy(tempDirectoryNameCString, tempDirectoryTemplateCString, bufferLength);

    char * dirPath = mkdtemp(tempDirectoryNameCString);
    if (  ! dirPath  ) {
        appendLog([NSString stringWithFormat: @"Unable to create a temporary directory at '%s': error %d (%s)",
                   tempDirectoryNameCString, errno, strerror(errno)]);
        exit(-1);
    }

    NSString *tempFolder = [self stringWithFileSystemRepresentation: tempDirectoryNameCString
                                                             length: strlen(tempDirectoryNameCString)];
    // Change from /var to /private/var to avoid using a symlink
    if (  [tempFolder hasPrefix: @"/var/"]  ) {
        NSDictionary * fileAttributes = [self tbFileAttributesAtPath: @"/var" traverseLink: NO];
        if (  [[fileAttributes objectForKey: NSFileType] isEqualToString: NSFileTypeSymbolicLink]  ) {
            if ( [[self tbPathContentOfSymbolicLinkAtPath: @"/var"] isEqualToString: @"private/var"]  ) {
                NSString * afterVar = [tempFolder substringFromIndex: 5];
                tempFolder = [@"/private/var" stringByAppendingPathComponent:afterVar];
            } else {
                appendLog(@"Warning: /var is a symlink but not to /private/var so it is being left intact");
            }
        }
    }

    free(tempDirectoryNameCString);

    // End of code from http://cocoawithlove.com/2009/07/temporary-files-and-folders-in-cocoa.html
    //**********************************************************************************************

    return tempFolder;
}

-(BOOL) setOwnershipOfItemAtPath: (NSString *) path
                           owner: (uid_t)      owner
                           group: (gid_t)      group
                     recursively: (BOOL)       recursively {

    if (  lchown(path.fileSystemRepresentation, owner, group) != 0  ) {
        appendLog([NSString stringWithFormat: @"lchown('%@', %u, %u) failed with error %d (%s)",
                   path, owner, group, errno, strerror(errno)]);
        return NO;
    }

    if (  recursively  ) {

        // If directory, set ownership of all descendants
        struct stat statbuf;
        if (  lstat(path.fileSystemRepresentation, &statbuf) != 0  ) {
            appendLog([NSString stringWithFormat: @"lstat('%@') failed with error %d (%s)",
                       path, errno, strerror(errno)]);
            return NO;
        }

        if (  S_ISDIR(statbuf.st_mode) != 0  ) {
            NSDirectoryEnumerator * dirE = [self enumeratorAtPath: path];
            NSString * filename;
            while (  (filename = dirE.nextObject)  ) {
                NSString * fullPath = [path stringByAppendingPathComponent: filename];
                if (  lchown(fullPath.fileSystemRepresentation, owner, group) != 0  ) {
                    appendLog([NSString stringWithFormat: @"lchown('%@', %u, %u) failed with error %d (%s)",
                               fullPath, owner, group, errno, strerror(errno)]);
                    return NO;
                }
            }
        }
    }

    return YES;
}

-(NSString *) exactNameOfItemAtPath: (NSString *) path {

    // Returns the name of the file as stored on disk, which is decomposed Unicode.

    // Assumes 3 header fields of 4 bytes each followed by the name (from empirical testing on macOS 15.8.3)
    enum { kUnknonwnOffset =  0 };
    enum { kOffsetOffset   =  4 };
    enum { kLengthOffset   =  8 };
    enum { kNameOffset     = 12 };

    char pathBuf[MAXPATHLEN];
    if (  ! [path getFileSystemRepresentation: pathBuf
                                    maxLength: MAXPATHLEN]  ) {
        return nil;
    }

    struct attrlist attrs;
    memset(&attrs, 0, sizeof(attrs));
    attrs.bitmapcount = ATTR_BIT_MAP_COUNT;
    attrs.commonattr = ATTR_CMN_NAME;

    char nameBuffer[kNameOffset + (NAME_MAX * 3) + 1 + 12]; // header field length + NAME_MAX * 3 bytes/unicodeChar + 1 zero byte after name

    if (getattrlist(pathBuf, &attrs, nameBuffer, sizeof(nameBuffer), FSOPT_NOFOLLOW)
        != 0) {
        return nil; // ENOENT etc. — not found
    }

    // Read the offset and length fields at nameBuffer + 4 and nameBuffer + 8 (memcpy avoids any alignment concern)
    int32_t   offset = 0;
    memcpy(& offset, nameBuffer + kOffsetOffset, sizeof(offset));
    offset += 4;

    u_int32_t declaredLength = 0;
    memcpy(& declaredLength, nameBuffer + kLengthOffset, sizeof(declaredLength));

    const char *nameStart = nameBuffer + kNameOffset;

    // Defensive consistency checks
    if (  offset != kNameOffset  ) {
        return nil; // layout didn't match expectations.
    }
    size_t actualLength = strnlen(nameStart, NAME_MAX + 1);
    if (   (actualLength == 0)
        || (actualLength > (NAME_MAX * 3))
        || (declaredLength != actualLength + 1)  ) {
        return nil; // layout didn't match expectations
    }

    return [[[NSString alloc] initWithBytes: nameStart
                                     length: actualLength
                                   encoding: NSUTF8StringEncoding]
            autorelease];
}

-(BOOL) itemWithExactNameExistsAtPath: (NSString *) path {

    NSString * nameOnVolume = [self exactNameOfItemAtPath: path].precomposedStringWithCanonicalMapping;

    return [nameOnVolume isEqualToString: path.lastPathComponent];
}

-(BOOL) regularFileWithExactNameExistsAtPath: (NSString *) path {

    if (  [self itemWithExactNameExistsAtPath: path]  ) {
        NSError * err = nil;
        NSDictionary * attributes = [self attributesOfItemAtPath: path error: &err];
        if (  ! attributes  ) {
            Log(@"Error getting attributes of '%@':\n%@", path, err);
            return NO;
        }

        NSString * type = [attributes objectForKey: NSFileType];
        if (  ! type  ) {
            Log(@"Error getting NSFileType attribute of '%@'", path);
            return NO;
        }
        return [type isEqualToString: NSFileTypeRegular];
    }

    return NO;
}

@end
