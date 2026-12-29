/*
 * Copyright 2012, 2013, 2014, 2015, 2016, 2018 Jonathan K. Bullard. All rights reserved.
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

#import "ConfigurationParser.h"


#import "VPNConnection.h"


@implementation ConfigurationParser

+(ConfigurationParser *) parsedConfigurationForConnection: (VPNConnection *) connection {

    // Returns a parser for the OpenVPN configuration file for connection "connection"
    //
    // Returns nil if an error occurred

    NSString * contents = [connection condensedSanitizedConfigurationFileContents];
    if (  ! contents  ) {
        return nil;
    }

    return [ConfigurationParser parsedConfigurationWithString: contents];
}

+(ConfigurationParser *) parsedConfigurationAtPath: (NSString *) path {

    // Returns a parser for the OpenVPN configuration file at "path"
    //
    // Returns nil if an error occurred

    NSString * contents = [NSString stringWithContentsOfFile: path encoding: NSUTF8StringEncoding error: nil];
    if (  ! contents  ) {
        return nil;
    }
    
    return [ConfigurationParser parsedConfigurationWithString: contents];
}

static NSString * nextOpenVPNOptionWord(const char ** cursor) {

    // OpenVPN recognizes comments and quotes only at word boundaries: <ca># is not an inline tag.
    const char * p = *cursor;
    while (  isspace((unsigned char)*p) || (*p == '\\' && isspace((unsigned char)p[1]))  ) {
        p++;
    }
    if (  *p == '\\' && (!p[1] || p[1] == '#' || p[1] == ';')  ) {
        p++;
    }
    if (  ! *p || *p == '#' || *p == ';'  ) {
        return nil;
    }

    char quote = 0;
    if (  *p == '"' || *p == '\''  ) {
        quote = *p++;
    }
    const char * start = p;
    while (  *p && (quote ? *p != quote : ! isspace((unsigned char)*p))  ) {
        if (  *p == '\\' && quote != '\'' && p[1]  ) {
            p++;
        }
        p++;
    }
    *cursor = (quote && *p ? p + 1 : p);
    NSString * word = [[[NSString alloc] initWithBytes: start length: (NSUInteger)(p - start) encoding: NSUTF8StringEncoding] autorelease];
    if (  quote != '\'' && [word containsString: @"\\"]  ) {
        return [word stringByReplacingOccurrencesOfString: @"(?s)\\\\(.)" withString: @"$1" options: NSRegularExpressionSearch range: NSMakeRange(0, word.length)];
    }
    return word;
}

// Scan the original lines: the general parser joins backslash-newlines and strips "--" from every token.
+(NSString *) inspectedContentsAtPath: (NSString *) path
                   usesRealMacAddress: (BOOL *) usesRealMacAddress {

    NSString * contents = path ? [NSString stringWithContentsOfFile: path encoding: NSUTF8StringEncoding error: nil] : nil;

    // OpenVPN reads C strings and can follow nested config files outside the inspected copy.
    if (  ! contents || [contents containsString: @"\0"]  ) {
        return nil;
    }

    if (   ! [contents containsString: OPENVPN_USE_REAL_MAC_ADDRESS_AS_IV_HWADDR]
        && ! [contents containsString: @"config"]  ) {
        return contents;
    }

    NSString * endTag = nil;
    for (  NSString * line in [contents componentsSeparatedByString: @"\n"]  ) {
        const char * cursor = line.UTF8String;
        // OpenVPN's read_inline_file reads up to 255 bytes per fgets, even within a long line.
        while (  endTag && *cursor  ) {
            const char * end = cursor + strnlen(cursor, 255);
            while (  cursor < end && isspace((unsigned char)*cursor)  ) {
                cursor++;
            }
            const char * tag = endTag.UTF8String;
            size_t length = strlen(tag);
            if (  length <= (size_t)(end - cursor) && ! strncmp(cursor, tag, length)  ) {
                endTag = nil;
            }
            cursor = end;
        }
        NSString * option = nextOpenVPNOptionWord(&cursor);
        if (  ! option  ) {
            continue;
        }

        NSString * argument = nextOpenVPNOptionWord(&cursor);
        // OpenVPN strips "--" only from the first token, before processing "setenv opt".
        if (  [option hasPrefix: @"--"]  ) {
            option = [option substringFromIndex: 2];
        }
        if (  ! argument && [option hasPrefix: @"<"] && [option hasSuffix: @">"]  ) {
            option = [option substringWithRange: NSMakeRange(1, option.length - 2)];
            endTag = [NSString stringWithFormat: @"</%@>", option];
        } else if (  [option isEqualToString: @"setenv"] && [argument isEqualToString: @"opt"]  ) {
            option = nextOpenVPNOptionWord(&cursor);
            argument = nextOpenVPNOptionWord(&cursor);
        }
        if (  [option isEqualToString: @"config"]  ) {
            return nil;
        }
        if (  ! endTag && ! argument && [option isEqualToString: OPENVPN_USE_REAL_MAC_ADDRESS_AS_IV_HWADDR]  ) {
            *usesRealMacAddress = YES;
        }
    }
    return contents;
}

+(ConfigurationParser *) parsedConfigurationWithString: (NSString *) contents {

    // Returns a parser for OpenVPN configuration file contents in "contents"
    //
    // Returns nil if an error occurred

    NSMutableString * mContents = [[contents mutableCopy] autorelease];

    // Remove sequences of a backslash followed by a LF to merge lines that should be merged
    [mContents replaceOccurrencesOfString: @"\\\n" withString: @"" options: 0 range: NSMakeRange(0, mContents.length)];

    // Make sure configuration ends in a LF
    [mContents appendFormat: @"\n"];

    // Create the parser
    ConfigurationParser * parser = [[[ConfigurationParser alloc] init] autorelease];

    //
    // Parse each non-empty line of the configuration into the "lines" entry
    //
    NSMutableArray * result = nil;

    NSUInteger ix = 0;
    while (  ix < mContents.length  ) {
        NSRange r = [mContents rangeOfString: @"\n" options: 0 range: NSMakeRange(ix, mContents.length - ix)];
        if (  r.length == 0) {
            ix = mContents.length;
        } else {
            NSArray * a = [parser parseOpenVPNConfigurationLine: [mContents substringWithRange: NSMakeRange(ix, r.location - ix)]];
            if (  a  ) {
                if (  ! result  ) {
                    result = [[[NSMutableArray alloc] initWithCapacity: 100] autorelease];
                }
                [result addObject: a];
            }
            ix = r.location + 1;
        }
    }

    [parser setLines: [NSArray arrayWithArray: (  result
                                                ? result
                                                : @[]) ]];

    return parser;
}

    -(BOOL) skipWhitespaceAndCommentsInLine: (NSString *)   line
                               fromIndexPtr: (NSUInteger *) ix {

        // Returns TRUE, having updated *ix to point to the first non-whitespace character
        // in line or to the end of the line, whichever comes first,
        //
        // or returns FALSE if an error occurred

        while (  *ix < line.length  ) {

            NSString * ch1 = [line substringWithRange: NSMakeRange( *ix, 1)];

            if (  [WHITESPACE_CHARACTERS_IN_OPENVPN_CONFIGURATION_FILE containsString: ch1]  ) {
                // Whitespace: skip past it
                *ix = *ix + 1;
                continue;
            }

            if (   [ch1 isEqualToString: @";"]
                || [ch1 isEqualToString: @"#"]  ) {
                // Semicolon or hash: skip it and the rest of the line
                *ix = line.length;
                return TRUE;
            }

            // Not whitespace or the start of a comment, so it's the start of the next token
            return TRUE;
        }

        return TRUE;
    }

    -(NSString *) nextTokenInLine: (NSString *)   line
                     fromIndexPtr: (NSUInteger *) ix {

        // Returns a string containing the next token in line starting
        // with the character at *ix,
        //
        // or returns nil if an error occurred or there is no such token

        NSUInteger tokenStartIx = *ix;

        BOOL inSingleQuote = FALSE;
        BOOL inDoubleQuote = FALSE;

        while (  *ix < line.length  ) {

            NSString * ch = [line substringWithRange: NSMakeRange( *ix , 1)];

            *ix += 1;

            if (  inSingleQuote  ) {
                if (  [ch isEqualToString: @"'"]) {
                    inSingleQuote = FALSE;
                }
                continue;
            }

            if (  inDoubleQuote  ) {
                if (  [ch isEqualToString: @"\""]) {
                    inDoubleQuote = FALSE;
                }
                continue;
            }

            if (  [ch isEqualToString: @"'"]  ) {
                inSingleQuote = TRUE;
                continue;

            }

            if (  [ch isEqualToString: @"\""]  ) {
                inDoubleQuote = TRUE;
                continue;
            }

            if (   ( ! inSingleQuote)
                && ( ! inDoubleQuote)  ) {
                if (  [WHITESPACE_CHARACTERS_IN_OPENVPN_CONFIGURATION_FILE containsString: ch]  ) {
                    // Whitespace: end of token; make ix point to the whitespace character
                    *ix -= 1;
                    break;
                }
            }
        }

        if (  *ix == tokenStartIx  ) {
            return nil;
        }

        NSString * token = [line substringWithRange: NSMakeRange(tokenStartIx, *ix - tokenStartIx)];

        // If a token starts and ends with a double-quote or with a single-quote, don't include the quotes in the token
        // If a token starts with "--", don't include the "--" in the token unless the token does NOT start with "---"
        //                             (so we don't interfere with lines like "-----BEGIN OpenVPN Static key V1-----").
        for ( ; ; ) {
            if (   (token.length > 1)
                && (   ( [token hasPrefix: @"\""] && [token hasSuffix: @"\""] )
                    || ( [token hasPrefix: @"'"]  && [token hasSuffix: @"'"] ) )  ) {
                token = [token substringWithRange: NSMakeRange( 1, token.length - 2)];
            } else if (   [token hasPrefix: @"--"]
                       && ( ! [token hasPrefix: @"---"]  ) ) {
                token = [token substringFromIndex: 2];
            } else {
                break;
            }
        }

        return token;
    }

    -(NSArray *) parseOpenVPNConfigurationLine: (NSString *) line {

        // Returns an array containing a string for each option and parameter in the line.
        // or nil if an error occurred or are no options or parameters

        // Do not parse the sanitized placeholder comment
        if (  [line isEqualToString: @"[Security-related line(s) omitted]"]  ) {
            return nil;
        }

        NSMutableArray * arr = [[[NSMutableArray alloc] initWithCapacity:100] autorelease];

        NSUInteger ix = 0; // Current parsing point
        if (  ! [self skipWhitespaceAndCommentsInLine: line fromIndexPtr: &ix]  ) {
            return nil;
        }

        while ( ix < line.length  ) {
            NSString * token = [self nextTokenInLine: line fromIndexPtr: &ix];
            if (  token  ) {
                [arr addObject: token];
            }

            [self skipWhitespaceAndCommentsInLine: line fromIndexPtr: &ix];
        }

        if (  arr.count == 0) {
            arr = nil;
        }

        return arr;
    }

-(BOOL) doesNotContainAnyUnsafeOptions {

    NSEnumerator * e = [self.lines objectEnumerator];
    NSArray * arr;
    while (  (arr = e.nextObject)  ) {
        if (  [OPENVPN_OPTIONS_THAT_ARE_UNSAFE containsObject: arr.firstObject]  ) {
            return NO;
        }
    }

    if (  [self containsDnsUpdownCommand]  ) {
        return NO;
    }
    if (  [self containsDnsUpdownForce]  ) {
        return NO;
    }

    if (  [self containsAuthUserPassFile]  ) {
        return NO;
    }

    return YES;
}

-(BOOL) containsDnsUpdownForce {

    NSArray * arr = [self entriesWithOptionName: @"dns-updown" andFirstParameter: @"force"];
    return (arr.count != 0);
}

-(BOOL) containsDnsUpdownDisable {

    NSArray * arr = [self entriesWithOptionName: @"dns-updown" andFirstParameter: @"disable"];
    return (arr.count != 0);
}

-(BOOL) containsDnsUpdownCommand {

    NSArray * entries = [self entriesWithOptionName: @"dns-updown"];
    NSEnumerator * e = entries.objectEnumerator;
    NSArray * entry;
    while (  (entry = [e nextObject])  ) {
        if (  entry.count > 1  ) {
            if (   [entry[1] isNotEqualTo: @"disable"]
                && [entry[1] isNotEqualTo: @"force"]  ) {
                return TRUE;
            }
        }
    }
    return FALSE;
}

-(BOOL) containsAuthUserPassFile {

    NSArray * entries = [self entriesWithOptionName: @"auth-user-pass"];
    NSEnumerator * e = entries.objectEnumerator;
    NSArray * entry;
    while (  (entry = [e nextObject])  ) {
        if (  entry.count > 1  ) {
            if (  [entry[1] isEqualTo: @"username-only"]  ) {
                continue;
            }
            // Have auth-user-pass <file>
            return TRUE;
        }
    }
    return FALSE;
}


-(NSArray *) entries {

    // Returns an array containing an array of strings containing each option and its parameters
    //
    // or nil if there are such no options or parameters

    return self.lines;
}

-(NSArray *) entriesWithOptionName: (NSString *) name {

    // Returns an array containing an array of strings containing each option and its parameters
    // for each option whose name matches name,
    //
    // or nil if there are such no options or parameters

    return [self entriesWithOptionName: name
                     andFirstParameter: nil];
}

-(NSArray *) entriesWithOptionName: (NSString *) name
                 andFirstParameter: (NSString *) first {

    // Returns an array containing an array of strings containing each option and its parameters
    // for each option whose name matches name and first parameter matches first,
    //
    // or nil if there are no such options or parameters.
    //
    // If first == nil, only the option's name must match name.

    NSMutableArray * result = nil;

    NSArray * arr;
    NSEnumerator * en = [self.lines objectEnumerator];
    while (  (arr = en.nextObject)  ) {
        if (   (arr.count > 0)
            && [name isEqualToString: arr[0]]  ) {
            if (   (   (arr.count > 1)
                    && [first isEqualToString: arr[1]]
                    )
                || ( ! first ) ) {
                if (  ! result  ) {
                    result = [[[NSMutableArray alloc] initWithCapacity: 100] autorelease];
                }
                [result addObject: arr];
            }
        }
    }

    return result;
}

TBSYNTHESIZE_OBJECT(retain, NSArray *, lines, setLines)

@end

