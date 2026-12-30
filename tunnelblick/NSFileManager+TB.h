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

#import <Foundation/Foundation.h>


@interface NSFileManager (TB)

-(BOOL)           tbChangeFileAttributes:(NSDictionary *)attributes
                                  atPath:(NSString *)path;

-(BOOL)           tbCopyPath:(NSString *)source
                      toPath:(NSString *)destination
                     handler:(id)handler;

-(BOOL) setOwnershipOfItemAtPath: (NSString *) path
                           owner: (uid_t)      owner
                           group: (gid_t)      group
                     recursively: (BOOL)       recursively;

-(BOOL)         tbCopyFileAtPath: (NSString *) source
                          toPath: (NSString *) destination
 ownedByRootWheelWithPermissions: (mode_t)     permissions;

-(BOOL)    tbCopyItemAtPath: (NSString *) source
 toBeOwnedByRootWheelAtPath: (NSString *) destination;

-(BOOL)           tbCreateDirectoryAtPath:(NSString *)path
			  withIntermediateDirectories:(BOOL)withIntermediateDirectories
							   attributes:(NSDictionary *)attributes;

-(BOOL)           tbCreateSymbolicLinkAtPath:(NSString *)path
                                 pathContent:(NSString *)otherPath;

-(NSArray *)      tbDirectoryContentsAtPath:(NSString *)path;

-(NSString *) freshTemporaryDirectoryPath;

-(NSDictionary *) tbFileAttributesAtPath:(NSString *)path
                            traverseLink:(BOOL)flag;

-(BOOL)           tbMovePath:(NSString *)source
                      toPath:(NSString *)destination
                     handler:(id)handler;

-(BOOL)           tbRemoveFileAtPath:(NSString *)path
                             handler:(id)handler;

-(BOOL)           tbRemovePathIfItExists: (NSString *) path;

-(BOOL) tbReplaceItemAtPath: (NSString *) targetPath
      withCopyOfItemAtPath: (NSString *) sourcePath;

-(BOOL)           tbForceRenamePath: (NSString *) sourcePath
                             toPath: (NSString *) targetPath;

-(BOOL) tbForceMovePath: (NSString *) sourcePath
                 toPath: (NSString *) targetPath;

-(NSString *)     tbPathContentOfSymbolicLinkAtPath:(NSString *)path;

-(BOOL) itemWithExactNameExistsAtPath: (NSString *) path;

-(BOOL) regularFileWithExactNameExistsAtPath: (NSString *) path;

@end
