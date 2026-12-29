/*
 * SmartHighlight.mm - Native macOS Notepad++ plugin
 *
 * Docked right-side highlight panel with persistent keyword list.
 * Storage : <plugins config dir>/SmartHighlight_highlights.json  (auto)
 *           resolved via NPPM_GETPLUGINSCONFIGDIR; on Nextpad++ this is
 *           ~/Library/Application Support/Nextpad++/plugins/Config/
 * Export  : any path with .cch extension                              (manual)
 *
 * Panel features
 *   Add          - add selected text / word under cursor as new entry
 *   Delete       - remove selected entry from list and document
 *   New          - clear all entries and document indicators
 *   Select All   - enable every checkbox -> apply to document
 *   Unselect All - disable every checkbox -> remove from document
 *   Refresh      - re-apply all enabled entries to current document
 *   Search Next  - go to next match (of selected row, or all)
 *   Search Prev  - go to previous match
 *   Open         - load .cch / .json keyword list
 *   Save         - export current list to .cch file
 */

#include "NppPluginInterfaceMac.h"

// Scintilla message IDs
#define SCI_GETLENGTH               2006
#define SCI_GETCURRENTPOS           2008
#define SCI_GETTEXT                 2182
#define SCI_GETSELECTIONSTART       2143
#define SCI_GETSELECTIONEND         2145
#define SCI_BEGINUNDOACTION         2078
#define SCI_ENDUNDOACTION           2079
#define SCI_SETTARGETSTART          2190
#define SCI_SETTARGETEND            2192
#define SCI_REPLACETARGET           2194
#define SCI_POSITIONFROMPOINTCLOSE  2023
#define SCI_POSITIONFROMLINE        2167
#define SCI_WORDSTARTPOSITION       2266
#define SCI_WORDENDPOSITION         2267
#define SCI_GOTOPOS                 2025
#define SCI_SCROLLCARET             2169
#define SCI_INDICSETSTYLE           2080
#define SCI_INDICSETFORE            2082
#define SCI_INDICSETALPHA           2523
#define SCI_INDICSETOUTLINEALPHA    2526
#define SCI_INDICSETUNDER           2510
#define SCI_SETINDICATORCURRENT     2500
#define SCI_SETINDICATORVALUE       2502
#define SCI_INDICATORFILLRANGE      2504
#define SCI_INDICATORCLEARRANGE     2505
#define SCI_INDICATORVALUEAT        2506
#define SCI_INDICATOREND            2509
#define SCI_INDICSETFLAGS           2684
#define SC_INDICFLAG_VALUEFORE      1
#define SC_INDICVALUEBIT            0x1000000
#define INDIC_STRAIGHTBOX           8
#define INDIC_TEXTFORE              17

// Scintilla notifications (subset)
#define SCN_UPDATEUI                2007
#define SCN_DWELLSTART              2016
#define SCN_DWELLEND                2017
#define SC_UPDATE_V_SCROLL          0x4
// Scintilla line-from-position
#define SCI_LINEFROMPOSITION        2166
// Visible-range, target-text and call-tip messages
#define SCI_GETFIRSTVISIBLELINE     2152
#define SCI_GETLINECOUNT            2154
#define SCI_DOCLINEFROMVISIBLE      2221
#define SCI_LINESONSCREEN           2370
#define SCI_GETTEXTRANGE            2162
#define SCI_CALLTIPSHOW             2200
#define SCI_CALLTIPCANCEL           2201
#define SCI_SETMOUSEDWELLTIME       2264
#define SCI_GETLINEENDPOSITION      2136

// Nextpad++ macOS dock panel API (host extension).
#ifndef NPPM_DMM_REGISTERPANEL
#define NPPMSG                      (0x0400 + 1000)
#define NPPM_DMM_REGISTERPANEL      (NPPMSG + 501)
#define NPPM_DMM_SHOWPANEL          (NPPMSG + 502)
#define NPPM_DMM_HIDEPANEL          (NPPMSG + 503)
#define NPPM_DMM_UNREGISTERPANEL    (NPPMSG + 504)
#endif
// NPPM_DMM_SETPANELINFO (host ≥ 1.1.0) — restore metadata so the host can
// reopen the panel after a relaunch. Matches the host's NppPluginInterfaceMac.h.
#ifndef NPPM_DMM_SETPANELINFO
typedef struct NppPanelInfo {
    const char *moduleName;   /* plugin folder/module name */
    int32_t     cmdIndex;     /* FuncItem index of the show/toggle command */
} NppPanelInfo;
#define NPPM_DMM_SETPANELINFO       (NPPMSG + 505)
#endif
// Host ID-layout probe + indicator allocator (both standard NPP messages).
#ifndef NPPM_GETBOOKMARKID
#define NPPM_GETBOOKMARKID          (NPPMSG + 111)
#endif
#ifndef NPPM_ALLOCATEINDICATOR
#define NPPM_ALLOCATEINDICATOR      (NPPMSG + 113)
#endif

#import <Cocoa/Cocoa.h>
#import <dlfcn.h>
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#import <objc/runtime.h>

// Built with ARC: build.sh must pass -fobjc-arc and link Security.
#if !__has_feature(objc_arc)
#error "SmartHighlight.mm requires -fobjc-arc."
#endif

#include <algorithm>
#include <atomic>
#include <cstring>
#include <ctime>
#include <memory>
#include <regex>
#include <set>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

// Style palette
static const int MAX_STYLES     = 10;

// Keep style-to-indicator mapping explicit to avoid collisions with host/editor slots.
static const int kStyleIndicator[MAX_STYLES] = {
    15, 16, 17, 18, 24, 20, 21, 22, 23, 25
};

static inline int indicatorForStyle(int styleIndex) {
    if (styleIndex < 0 || styleIndex >= MAX_STYLES) styleIndex = 0;
    return kStyleIndicator[styleIndex];
}

static inline int rgb(int r, int g, int b) { return r | (g << 8) | (b << 16); }

// Default palette (used for reset)
static const int kDefaultStyleColor[MAX_STYLES] = {
    rgb( 64, 150, 255),   // 0 Vivid blue
    rgb( 78, 196,  92),   // 1 Vivid green
    rgb(245, 154,  52),   // 2 Vivid orange
    rgb(128, 128, 128),   // 3 Neutral gray
    rgb(235, 190,  32),   // 4 Gold
    rgb( 45, 190, 190),   // 5 Vivid teal
    rgb(168, 116, 238),   // 6 Vivid violet
    rgb(176, 182,  62),   // 7 Vivid olive
    rgb(228,  74,  74),   // 8 Vivid red
    rgb(204, 126, 170),   // 9 Vivid rose
};

// Mutable active palette (user-editable)
static int kStyleColor[MAX_STYLES] = {
    rgb( 64, 150, 255),
    rgb( 78, 196,  92),
    rgb(245, 154,  52),
    rgb(128, 128, 128),
    rgb(235, 190,  32),
    rgb( 45, 190, 190),
    rgb(168, 116, 238),
    rgb(176, 182,  62),
    rgb(228,  74,  74),
    rgb(204, 126, 170),
};

// Neutral names: the palette is user-editable, so a color word would stop matching the swatch.
static const char *kStyleNames[MAX_STYLES] = {
    "Color 1","Color 2","Color 3","Color 4","Color 5",
    "Color 6","Color 7","Color 8","Color 9","Color 10"
};

static NSColor *styleNSColor(int i) {
    if (i < 0 || i >= MAX_STYLES) i = 0;
    int c = kStyleColor[i];
    return [NSColor colorWithCalibratedRed:((c)       & 0xFF) / 255.0
                                     green:((c >>  8) & 0xFF) / 255.0
                                      blue:((c >> 16) & 0xFF) / 255.0
                                     alpha:1.0];
}

// Appearance-aware color: resolves at draw time so the panel follows light/dark mode.
static NSColor *ccDynamicColor(NSColor *light, NSColor *dark) {
    if (@available(macOS 10.15, *)) {
        return [NSColor colorWithName:nil dynamicProvider:^NSColor *(NSAppearance *appearance) {
            NSAppearanceName n = [appearance bestMatchFromAppearancesWithNames:
                                  @[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]];
            return [n isEqualToString:NSAppearanceNameDarkAqua] ? dark : light;
        }];
    }
    return light;
}

static NSColor *ccRGBColor(int r, int g, int b) {
    return [NSColor colorWithCalibratedRed:r / 255.0 green:g / 255.0 blue:b / 255.0 alpha:1.0];
}

static NSFont *ccMonoFont(CGFloat size, NSFontWeight weight) {
    if (@available(macOS 10.15, *)) {
        return [NSFont monospacedSystemFontOfSize:size weight:weight];
    }
    NSFont *fallback = [NSFont userFixedPitchFontOfSize:size];
    return fallback ?: [NSFont systemFontOfSize:size];
}

static bool ccHasSuffixCI(NSString *value, NSString *suffix) {
    if (!value || !suffix) return false;
    return [[value lowercaseString] hasSuffix:[suffix lowercaseString]];
}

static bool ccIsSupportedArchivePath(NSString *path) {
    if (!path) return false;
    return ccHasSuffixCI(path, @".zip") ||
           ccHasSuffixCI(path, @".tar") ||
           ccHasSuffixCI(path, @".tar.gz") ||
           ccHasSuffixCI(path, @".tgz") ||
           ccHasSuffixCI(path, @".gz") ||
           ccHasSuffixCI(path, @".7z") ||
           ccHasSuffixCI(path, @".rar");
}

// Host handle + sendMessage, populated by setInfo. Declared here rather than with
// the rest of the global state below because the helpers above need to ask the
// host where its settings directory is.
static NppData g_nppData = {};

static NSString *ccCiscoUdlXml() {
    return @"<?xml version=\"1.0\" encoding=\"UTF-8\" ?>\n"
           "<NotepadPlus>\n"
           "  <UserLang name=\"CiscoCollab\" ext=\"cfg txt gzo log\" udlVersion=\"2.1\">\n"
           "    <Settings>\n"
           "      <Global caseIgnored=\"no\" allowFoldOfComments=\"no\" foldCompact=\"no\" forcePureLC=\"0\" decimalSeparator=\"0\" />\n"
           "      <Prefix Keywords1=\"no\" Keywords2=\"no\" Keywords3=\"no\" Keywords4=\"no\" Keywords5=\"no\" Keywords6=\"no\" Keywords7=\"no\" Keywords8=\"no\" />\n"
           "    </Settings>\n"
           "    <KeywordLists>\n"
           "      <Keywords name=\"Comments\">00! 01 02 03 04</Keywords>\n"
           "      <Keywords name=\"Numbers, prefix1\">+-[({&lt;</Keywords>\n"
           "      <Keywords name=\"Numbers, prefix2\">|</Keywords>\n"
           "      <Keywords name=\"Numbers, extras1\">.,:/_</Keywords>\n"
           "      <Keywords name=\"Numbers, extras2\">@^*xX</Keywords>\n"
           "      <Keywords name=\"Numbers, suffix1\">])}&gt;|,;*</Keywords>\n"
           "      <Keywords name=\"Numbers, suffix2\">^</Keywords>\n"
           "      <Keywords name=\"Numbers, range\">-</Keywords>\n"
           "      <Keywords name=\"Operators1\">| : , = ( ) [ ] { } &lt; &gt; / \\ + - ^ *</Keywords>\n"
           "      <Keywords name=\"Operators2\"></Keywords>\n"
           "      <Keywords name=\"Folders in code1, open\"></Keywords>\n"
           "      <Keywords name=\"Folders in code1, middle\"></Keywords>\n"
           "      <Keywords name=\"Folders in code1, close\"></Keywords>\n"
           "      <Keywords name=\"Folders in code2, open\"></Keywords>\n"
           "      <Keywords name=\"Folders in code2, middle\"></Keywords>\n"
           "      <Keywords name=\"Folders in code2, close\"></Keywords>\n"
           "      <Keywords name=\"Folders in comment, open\"></Keywords>\n"
           "      <Keywords name=\"Folders in comment, middle\"></Keywords>\n"
           "      <Keywords name=\"Folders in comment, close\"></Keywords>\n"
           "      <Keywords name=\"Keywords1\">access-list access-group extended standard crypto ipsec policy object-group object host static tunnel-group group-policy nat route pool deny permit any RoutePartition Pattern PatternType DialingPattern CallingPartyNumber CalledPartyNumber VoiceMailPilotNumber DisplayName CallingPartyName ConnectedPartyName RouteListName</Keywords>\n"
           "      <Keywords name=\"Keywords2\">INVITE OPTIONS REFER PRACK CANCEL ACK BYE INFO SUBSCRIBE NOTIFY UPDATE REGISTER User-Agent SdlSig-I SdlSig-O SdlSig-D CcT302ToInd StationT302 csf.voicemail csf.cert.utils csf.httpclient</Keywords>\n"
           "      <Keywords name=\"Keywords3\">AuthnRequest InResponseTo SingleSignOnService AssertionConsumerService idpEntityID spEntityID CtiCallRecordingStartedNotify CtiCallRecordingEndedNotify CtiCallAttributeInfoNotify CtiDeviceOpenDeviceReq RequestXmfConnectionMediaForking NotifyXmfConnectionData C_MediaFork_Start MEDIAFORK_Prepare_MediaEstablishedDone MEDIAFORK_Start_StartDone cc_api_call_disconnected mwiTargetDn maxDeskPickupWaitTime DATransformMatch MTPNeededDueToDTMFCapMismatch</Keywords>\n"
           "      <Keywords name=\"Keywords4\">Failed Error ERROR failed fail error AppError SdlError FailureResponse</Keywords>\n"
           "      <Keywords name=\"Keywords5\">party1DTMF party2DTMF MTPInsertionReason SoftKeyEvent SMDMSharedData::findLocalDevice</Keywords>\n"
           "      <Keywords name=\"Keywords6\"></Keywords>\n"
           "      <Keywords name=\"Keywords7\"></Keywords>\n"
           "      <Keywords name=\"Keywords8\"></Keywords>\n"
           "      <Keywords name=\"Delimiters\">00 01 02 03 04 05 06 07 08 09 10 11 12 13 14 15 16 17 18 19 20 21 22 23</Keywords>\n"
           "    </KeywordLists>\n"
           "    <Styles>\n"
           "      <WordsStyle name=\"DEFAULT\"           fgColor=\"202020\" bgColor=\"FFFFFF\" colorStyle=\"1\" fontStyle=\"0\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"COMMENTS\"          fgColor=\"8A8A8A\" bgColor=\"FFFFFF\" colorStyle=\"1\" fontStyle=\"2\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"LINE COMMENTS\"     fgColor=\"8A8A8A\" bgColor=\"FFFFFF\" colorStyle=\"1\" fontStyle=\"2\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"NUMBERS\"           fgColor=\"E06C00\" bgColor=\"FFFFFF\" colorStyle=\"1\" fontStyle=\"1\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"KEYWORDS1\"         fgColor=\"004E98\" bgColor=\"FFFFFF\" colorStyle=\"1\" fontStyle=\"1\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"KEYWORDS2\"         fgColor=\"0D9488\" bgColor=\"FFFFFF\" colorStyle=\"1\" fontStyle=\"1\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"KEYWORDS3\"         fgColor=\"166534\" bgColor=\"FFFFFF\" colorStyle=\"1\" fontStyle=\"1\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"KEYWORDS4\"         fgColor=\"D62828\" bgColor=\"FFFFFF\" colorStyle=\"1\" fontStyle=\"1\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"KEYWORDS5\"         fgColor=\"7C3AED\" bgColor=\"FFFFFF\" colorStyle=\"1\" fontStyle=\"1\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"KEYWORDS6\"         fgColor=\"000000\" bgColor=\"FFFFFF\" colorStyle=\"0\" fontStyle=\"0\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"KEYWORDS7\"         fgColor=\"000000\" bgColor=\"FFFFFF\" colorStyle=\"0\" fontStyle=\"0\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"KEYWORDS8\"         fgColor=\"000000\" bgColor=\"FFFFFF\" colorStyle=\"0\" fontStyle=\"0\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"OPERATORS\"         fgColor=\"C026D3\" bgColor=\"FFFFFF\" colorStyle=\"1\" fontStyle=\"1\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"FOLDER IN CODE1\"   fgColor=\"000000\" bgColor=\"FFFFFF\" fontStyle=\"0\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"FOLDER IN CODE2\"   fgColor=\"000000\" bgColor=\"FFFFFF\" fontStyle=\"0\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"FOLDER IN COMMENT\" fgColor=\"000000\" bgColor=\"FFFFFF\" fontStyle=\"0\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"DELIMITERS1\"       fgColor=\"000000\" bgColor=\"FFFFFF\" fontStyle=\"0\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"DELIMITERS2\"       fgColor=\"000000\" bgColor=\"FFFFFF\" fontStyle=\"0\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"DELIMITERS3\"       fgColor=\"000000\" bgColor=\"FFFFFF\" fontStyle=\"0\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"DELIMITERS4\"       fgColor=\"000000\" bgColor=\"FFFFFF\" fontStyle=\"0\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"DELIMITERS5\"       fgColor=\"000000\" bgColor=\"FFFFFF\" fontStyle=\"0\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"DELIMITERS6\"       fgColor=\"000000\" bgColor=\"FFFFFF\" fontStyle=\"0\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"DELIMITERS7\"       fgColor=\"000000\" bgColor=\"FFFFFF\" fontStyle=\"0\" nesting=\"0\" />\n"
           "      <WordsStyle name=\"DELIMITERS8\"       fgColor=\"000000\" bgColor=\"FFFFFF\" fontStyle=\"0\" nesting=\"0\" />\n"
           "    </Styles>\n"
           "  </UserLang>\n"
           "</NotepadPlus>\n";
}

// userDefineLangs lives under the host's settings directory, which is
// cloud-redirectable (the host resolves it as `cloud ?: local`). Asking the host
// is the only way to land where it actually reads: a hardcoded Application
// Support path silently writes to the wrong place once "Settings on cloud" is on,
// and the UDL simply never appears in the Language menu.
static NSString *ccNextpadUserDefineLangDir() {
    char buf[4096] = {};
    if (g_nppData._sendMessage && g_nppData._nppHandle) {
        g_nppData._sendMessage(g_nppData._nppHandle,
                               NPPM_GETNPPSETTINGSDIRPATH,
                               sizeof(buf), (intptr_t)buf);
    }

    NSString *settings = (buf[0] == '/') ? [NSString stringWithUTF8String:buf] : nil;
    if (settings.length == 0) {
        // Only if the host does not answer.
        NSString *home = NSHomeDirectory();
        if (home.length == 0) return nil;
        settings = [home stringByAppendingPathComponent:@"Library/Application Support/Nextpad++"];
    }
    return [settings stringByAppendingPathComponent:@"userDefineLangs"];
}

static void ccShowInfoAlert(NSString *title, NSString *message) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = title ?: @"CiscoCollab";
        alert.informativeText = message ?: @"";
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
    });
}

static NSString *ccStripArchiveExtension(NSString *fileName) {
    if (!fileName) return @"archive";
    NSString *lower = [fileName lowercaseString];
    NSArray<NSString *> *suffixes = @[@".tar.gz", @".tgz", @".tar", @".zip", @".7z", @".rar", @".gz"];
    for (NSString *s in suffixes) {
        if ([lower hasSuffix:s]) {
            return [fileName substringToIndex:(fileName.length - s.length)];
        }
    }
    return [fileName stringByDeletingPathExtension];
}

static NSString *ccUniqueNestedOutputDir(NSString *archivePath) {
    NSString *parent = [archivePath stringByDeletingLastPathComponent];
    NSString *base = ccStripArchiveExtension([archivePath lastPathComponent]);
    NSString *candidate = [parent stringByAppendingPathComponent:base];

    if (![[NSFileManager defaultManager] fileExistsAtPath:candidate]) {
        return candidate;
    }

    candidate = [parent stringByAppendingPathComponent:[base stringByAppendingString:@"_nested"]];
    if (![[NSFileManager defaultManager] fileExistsAtPath:candidate]) {
        return candidate;
    }

    NSInteger i = 2;
    while ([[NSFileManager defaultManager] fileExistsAtPath:candidate]) {
        candidate = [parent stringByAppendingPathComponent:
                     [NSString stringWithFormat:@"%@_nested_%ld", base, (long)i]];
        i++;
    }
    return candidate;
}

// Recoverable removal. Archives selected by the user (and archives unpacked out
// of them) are their data, so they go to the Trash rather than being unlinked.
// A failure here leaves the file in place: never fall back to a hard delete.
// trashedPath (optional) receives where the item landed, so the caller can tell
// the user where to recover it from.
static bool ccTrashItemAtPath(NSString *path, NSString **trashedPath, NSString **errorText) {
    if (path.length == 0) return false;
    NSError *err = nil;
    NSURL *landed = nil;
    if ([[NSFileManager defaultManager] trashItemAtURL:[NSURL fileURLWithPath:path]
                                      resultingItemURL:&landed
                                                 error:&err]) {
        if (trashedPath) *trashedPath = landed.path;
        return true;
    }
    if (errorText) {
        *errorText = err.localizedDescription ?: @"unknown error";
    }
    return false;
}

static bool ccRunTask(NSString *launchPath,
                      NSArray<NSString *> *args,
                      NSString **errorText) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm isExecutableFileAtPath:launchPath]) {
        if (errorText) *errorText = [NSString stringWithFormat:@"Missing tool: %@", launchPath];
        return false;
    }

    NSPipe *errPipe = [NSPipe pipe];
    NSTask *task = [[NSTask alloc] init];
    task.launchPath = launchPath;
    task.arguments = args ?: @[];
    // stdout is never read here, so it must not be a pipe: a chatty tool (7z
    // prints a line per entry) fills the 64KB pipe buffer, blocks forever, and
    // waitUntilExit below never returns.
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    task.standardError = errPipe;

    @try {
        [task launch];
    } @catch (NSException *ex) {
        if (errorText) *errorText = [NSString stringWithFormat:@"Failed launching %@: %@", launchPath, ex.reason ?: @"unknown"];
        return false;
    }

    // Drain stderr before waiting, for the same reason.
    NSData *errData = [[errPipe fileHandleForReading] readDataToEndOfFile];
    [task waitUntilExit];
    if (task.terminationStatus != 0) {
        NSString *stderrStr = [[NSString alloc] initWithData:errData encoding:NSUTF8StringEncoding];
        if (stderrStr.length == 0) stderrStr = @"Unknown extraction error";
        if (errorText) *errorText = [NSString stringWithFormat:@"%@", stderrStr];
        return false;
    }
    return true;
}

static bool ccRunTaskCapture(NSString *launchPath,
                             NSArray<NSString *> *args,
                             NSString **stdoutText,
                             NSString **stderrText,
                             int *exitCode) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm isExecutableFileAtPath:launchPath]) {
        if (stderrText) *stderrText = [NSString stringWithFormat:@"Missing tool: %@", launchPath];
        if (exitCode) *exitCode = -1;
        return false;
    }

    NSPipe *outPipe = [NSPipe pipe];
    NSPipe *errPipe = [NSPipe pipe];
    NSTask *task = [[NSTask alloc] init];
    task.launchPath = launchPath;
    task.arguments = args ?: @[];
    task.standardOutput = outPipe;
    task.standardError = errPipe;

    @try {
        [task launch];
    } @catch (NSException *ex) {
        if (stderrText) *stderrText = [NSString stringWithFormat:@"Failed launching %@: %@", launchPath, ex.reason ?: @"unknown"];
        if (exitCode) *exitCode = -1;
        return false;
    }

    // Both pipes must be drained concurrently, and before waiting: whichever
    // stream is left unread blocks the child once it fills the 64KB buffer.
    __block NSData *outData = nil;
    dispatch_semaphore_t outDone = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            outData = [[outPipe fileHandleForReading] readDataToEndOfFile];
        }
        dispatch_semaphore_signal(outDone);
    });
    NSData *errData = [[errPipe fileHandleForReading] readDataToEndOfFile];
    dispatch_semaphore_wait(outDone, DISPATCH_TIME_FOREVER);
    [task waitUntilExit];

    NSString *out = [[NSString alloc] initWithData:(outData ?: [NSData data]) encoding:NSUTF8StringEncoding] ?: @"";
    NSString *err = [[NSString alloc] initWithData:errData encoding:NSUTF8StringEncoding] ?: @"";

    if (stdoutText) *stdoutText = out;
    if (stderrText) *stderrText = err;
    if (exitCode) *exitCode = (int)task.terminationStatus;
    return task.terminationStatus == 0;
}

static NSString *ccPrettyPrintXmlFragment(NSString *xmlInput, NSString **errorText) {
    if (!xmlInput || xmlInput.length == 0) {
        if (errorText) *errorText = @"Empty XML input.";
        return nil;
    }

    NSError *parseErr = nil;
    NSXMLDocument *doc = [[NSXMLDocument alloc] initWithXMLString:xmlInput
                                                           options:0
                                                             error:&parseErr];
    if (!doc || parseErr) {
        if (errorText) *errorText = [NSString stringWithFormat:@"XML parse error: %@",
                                     parseErr.localizedDescription ?: @"unknown"];
        return nil;
    }

    NSData *prettyData = [doc XMLDataWithOptions:NSXMLNodePrettyPrint];
    if (!prettyData || prettyData.length == 0) {
        if (errorText) *errorText = @"Failed generating pretty-printed XML.";
        return nil;
    }

    NSString *pretty = [[NSString alloc] initWithData:prettyData encoding:NSUTF8StringEncoding];
    if (!pretty || pretty.length == 0) {
        if (errorText) *errorText = @"Failed converting pretty XML to UTF-8 text.";
        return nil;
    }
    return pretty;
}

static NSString *ccExtractX509Base64FromText(NSString *text) {
    if (!text || text.length == 0) return nil;
    NSError *reErr = nil;
    NSRegularExpression *re = [NSRegularExpression
        regularExpressionWithPattern:@"<(?:ds:)?X509Certificate>\\s*([A-Za-z0-9+/=\\r\\n\\t ]+?)\\s*</(?:ds:)?X509Certificate>"
                         options:(NSRegularExpressionCaseInsensitive | NSRegularExpressionDotMatchesLineSeparators)
                           error:&reErr];
    if (reErr || !re) return nil;
    NSTextCheckingResult *m = [re firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
    if (!m || [m numberOfRanges] < 2) return nil;
    NSRange rg = [m rangeAtIndex:1];
    if (rg.location == NSNotFound || rg.length == 0) return nil;
    NSString *b64 = [text substringWithRange:rg];
    NSArray<NSString *> *parts = [b64 componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return [parts componentsJoinedByString:@""];
}

static NSString *ccPemFromDer(NSData *der) {
    if (!der || der.length == 0) return nil;
    NSString *b64 = [der base64EncodedStringWithOptions:0];
    if (!b64 || b64.length == 0) return nil;

    NSMutableString *pem = [NSMutableString stringWithString:@"-----BEGIN CERTIFICATE-----\n"];
    NSUInteger idx = 0;
    while (idx < b64.length) {
        NSUInteger chunk = MIN((NSUInteger)64, b64.length - idx);
        [pem appendFormat:@"%@\n", [b64 substringWithRange:NSMakeRange(idx, chunk)]];
        idx += chunk;
    }
    [pem appendString:@"-----END CERTIFICATE-----\n"];
    return pem;
}

static NSString *ccX509NameString(NSDictionary *values, CFTypeRef oid) {
    NSDictionary *entry = values[(__bridge id)oid];
    NSArray *parts = entry[(__bridge id)kSecPropertyKeyValue];
    if (![parts isKindOfClass:[NSArray class]]) return nil;
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSDictionary *p in parts) {
        if (![p isKindOfClass:[NSDictionary class]]) continue;
        NSString *label = p[(__bridge id)kSecPropertyKeyLabel];
        id val = p[(__bridge id)kSecPropertyKeyValue];
        if (![label isKindOfClass:[NSString class]] || ![val isKindOfClass:[NSString class]]) continue;
        [out addObject:[NSString stringWithFormat:@"%@=%@", label, val]];
    }
    return out.count ? [out componentsJoinedByString:@", "] : nil;
}

static NSString *ccX509DateString(NSDictionary *values, CFTypeRef oid) {
    NSDictionary *entry = values[(__bridge id)oid];
    id val = entry[(__bridge id)kSecPropertyKeyValue];
    NSDate *d = nil;
    if ([val isKindOfClass:[NSDate class]])        d = val;
    else if ([val isKindOfClass:[NSNumber class]]) d = [NSDate dateWithTimeIntervalSinceReferenceDate:[val doubleValue]];
    if (!d) return nil;
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    f.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
    f.dateFormat = @"yyyy-MM-dd HH:mm:ss 'UTC'";
    return [f stringFromDate:d];
}

// Decode a DER certificate with the Security framework (no subprocess/temp file).
static NSString *ccDecodeX509SummaryFromDer(NSData *der) {
    SecCertificateRef cert = SecCertificateCreateWithData(kCFAllocatorDefault, (__bridge CFDataRef)der);
    if (!cert) return nil;

    NSArray *keys = @[(__bridge id)kSecOIDX509V1SubjectName,
                      (__bridge id)kSecOIDX509V1IssuerName,
                      (__bridge id)kSecOIDX509V1ValidityNotBefore,
                      (__bridge id)kSecOIDX509V1ValidityNotAfter,
                      (__bridge id)kSecOIDX509V1SerialNumber];
    CFErrorRef cfErr = NULL;
    CFDictionaryRef raw = SecCertificateCopyValues(cert, (__bridge CFArrayRef)keys, &cfErr);
    if (cfErr) CFRelease(cfErr);
    CFRelease(cert);
    if (!raw) return nil;
    NSDictionary *values = CFBridgingRelease(raw);

    NSString *subject = ccX509NameString(values, kSecOIDX509V1SubjectName);
    NSString *issuer  = ccX509NameString(values, kSecOIDX509V1IssuerName);
    NSString *from    = ccX509DateString(values, kSecOIDX509V1ValidityNotBefore);
    NSString *to      = ccX509DateString(values, kSecOIDX509V1ValidityNotAfter);
    id serialVal      = values[(__bridge id)kSecOIDX509V1SerialNumber][(__bridge id)kSecPropertyKeyValue];
    if (!subject || !issuer || !from || !to) return nil;

    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(der.bytes, (CC_LONG)der.length, digest);
    NSMutableArray<NSString *> *hex = [NSMutableArray array];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++)
        [hex addObject:[NSString stringWithFormat:@"%02X", digest[i]]];

    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"subject=%@\n", subject];
    [out appendFormat:@"issuer=%@\n", issuer];
    [out appendFormat:@"notBefore=%@\n", from];
    [out appendFormat:@"notAfter=%@\n", to];
    if ([serialVal isKindOfClass:[NSString class]])
        [out appendFormat:@"serial=%@\n", serialVal];
    [out appendFormat:@"sha256 Fingerprint=%@\n", [hex componentsJoinedByString:@":"]];
    return out;
}

static NSString *ccDecodeX509SummaryFromText(NSString *text, NSString **errorText) {
    NSString *b64 = ccExtractX509Base64FromText(text);
    if (!b64 || b64.length == 0) {
        if (errorText) *errorText = @"No <X509Certificate> block found in selected context.";
        return nil;
    }

    NSData *der = [[NSData alloc] initWithBase64EncodedString:b64
                                                      options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if (!der || der.length == 0) {
        if (errorText) *errorText = @"Base64 decode failed for <X509Certificate>.";
        return nil;
    }

    NSString *native = ccDecodeX509SummaryFromDer(der);
    if (native.length > 0) return native;

    // Fallback: openssl subprocess.
    NSString *pem = ccPemFromDer(der);
    if (!pem) {
        if (errorText) *errorText = @"Failed to convert DER certificate into PEM.";
        return nil;
    }

    NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"cc_cert_%@.pem", [[NSUUID UUID] UUIDString]]];
    NSError *writeErr = nil;
    BOOL ok = [pem writeToFile:tmpPath atomically:YES encoding:NSUTF8StringEncoding error:&writeErr];
    if (!ok || writeErr) {
        if (errorText) *errorText = [NSString stringWithFormat:@"Failed writing temp PEM: %@",
                                     writeErr.localizedDescription ?: @"unknown"];
        return nil;
    }

    NSString *stdoutStr = nil;
    NSString *stderrStr = nil;
    int code = 0;
    bool ran = ccRunTaskCapture(@"/usr/bin/openssl",
                                @[@"x509", @"-in", tmpPath, @"-noout",
                                  @"-subject", @"-issuer", @"-dates", @"-serial", @"-fingerprint", @"-sha256"],
                                &stdoutStr,
                                &stderrStr,
                                &code);

    [[NSFileManager defaultManager] removeItemAtPath:tmpPath error:nil];

    if (!ran || code != 0) {
        if (errorText) {
            NSString *msg = stderrStr.length ? stderrStr : @"openssl x509 failed";
            *errorText = [NSString stringWithFormat:@"OpenSSL decode failed: %@", msg];
        }
        return nil;
    }

    return stdoutStr ?: @"";
}

static NSString *ccQ850CauseMeaning(int cause) {
    switch (cause) {
        case 1:   return @"Unallocated (unassigned) number";
        case 2:   return @"No route to specified transit network";
        case 3:   return @"No route to destination";
        case 16:  return @"Normal call clearing";
        case 17:  return @"User busy";
        case 18:  return @"No user responding";
        case 19:  return @"No answer from user (user alerted)";
        case 21:  return @"Call rejected";
        case 22:  return @"Number changed";
        case 27:  return @"Destination out of order";
        case 28:  return @"Invalid number format (incomplete number)";
        case 31:  return @"Normal, unspecified";
        case 34:  return @"No circuit/channel available";
        case 38:  return @"Network out of order";
        case 41:  return @"Temporary failure";
        case 42:  return @"Switching equipment congestion";
        case 47:  return @"Resource unavailable, unspecified";
        case 57:  return @"Bearer capability not authorized";
        case 58:  return @"Bearer capability not presently available";
        case 65:  return @"Bearer capability not implemented";
        case 79:  return @"Service or option not implemented, unspecified";
        case 87:  return @"User not member of CUG";
        case 88:  return @"Incompatible destination";
        case 95:  return @"Invalid message, unspecified";
        case 96:  return @"Mandatory information element is missing";
        case 97:  return @"Message type non-existent or not implemented";
        case 98:  return @"Message not compatible with call state";
        case 99:  return @"Information element non-existent or not implemented";
        case 100: return @"Invalid information element contents";
        case 102: return @"Recovery on timer expiry";
        case 111: return @"Protocol error, unspecified";
        case 127: return @"Interworking, unspecified";
        default:  return @"Unknown/unspecified Q.850 cause";
    }
}

// Source of truth: CUCM_ENUMS from the CiscoCollab Sublime plugin (cucm_dtmf_hover).
static NSString *ccDtmfConfigMeaning(int code) {
    switch (code) {
        case 1: return @"BestEffort";
        case 2: return @"PreferOOB";
        case 3: return @"Prefer2833";
        case 4: return @"PreferBoth";
        default: return @"Unknown";
    }
}

static NSString *ccDtmfMethodMeaning(int code) {
    switch (code) {
        case 0: return @"NoDTMF";
        case 1: return @"OOB";
        case 2: return @"RFC2833";
        case 3: return @"OOB + RFC2833";
        case 4: return @"UnknownDTMF";
        default: return @"Unknown";
    }
}

static NSString *ccYesNoString(int value) {
    return value ? @"Yes" : @"No";
}

// "101:8000," -> "101:8000" (drops trailing separators and surrounding spaces)
static NSString *ccTrimPayloadSpec(const std::string &spec) {
    NSString *s = [NSString stringWithUTF8String:spec.c_str()] ?: @"";
    NSMutableCharacterSet *trim = [NSMutableCharacterSet whitespaceAndNewlineCharacterSet];
    [trim addCharactersInString:@",;"];
    return [s stringByTrimmingCharactersInSet:trim];
}

static bool ccIsLikelyBase64CertLine(const std::string &line) {
    if (line.empty()) return false;
    int useful = 0;
    for (char c : line) {
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n') continue;
        if ((c >= 'A' && c <= 'Z') ||
            (c >= 'a' && c <= 'z') ||
            (c >= '0' && c <= '9') ||
            c == '+' || c == '/' || c == '=') {
            useful++;
            continue;
        }
        return false;
    }
    return useful >= 24;
}

static NSString *ccExtractCertificateCandidateNearPosition(const std::string &doc, intptr_t pos) {
    if (doc.empty() || pos < 0 || pos > (intptr_t)doc.size()) return nil;

    const std::vector<std::pair<std::string, std::string>> tags = {
        {"<ds:X509Certificate>", "</ds:X509Certificate>"},
        {"<X509Certificate>", "</X509Certificate>"},
        {"-----BEGIN CERTIFICATE-----", "-----END CERTIFICATE-----"}
    };

    size_t pivot = (size_t)pos;
    for (const auto &tag : tags) {
        size_t start = doc.rfind(tag.first, pivot);
        if (start == std::string::npos) continue;
        size_t end = doc.find(tag.second, pivot);
        if (end == std::string::npos) continue;
        end += tag.second.size();
        std::string frag = doc.substr(start, end - start);
        return [[NSString alloc] initWithBytes:frag.data()
                                        length:frag.size()
                                      encoding:NSUTF8StringEncoding];
    }
    return nil;
}

static NSString *ccExtractBase64NeighborhoodCertificateCandidate(const std::string &doc, intptr_t pos) {
    if (doc.empty() || pos < 0 || pos > (intptr_t)doc.size()) return nil;

    intptr_t curLineStart = pos;
    while (curLineStart > 0 && doc[(size_t)curLineStart - 1] != '\n') curLineStart--;
    intptr_t curLineEnd = pos;
    while (curLineEnd < (intptr_t)doc.size() && doc[(size_t)curLineEnd] != '\n') curLineEnd++;
    std::string currentLine = doc.substr((size_t)curLineStart, (size_t)(curLineEnd - curLineStart));
    if (!ccIsLikelyBase64CertLine(currentLine)) return nil;

    intptr_t blockStart = curLineStart;
    intptr_t probeStart = curLineStart;
    while (probeStart > 0) {
        intptr_t prevEnd = probeStart - 1;
        intptr_t prevStart = prevEnd;
        while (prevStart > 0 && doc[(size_t)prevStart - 1] != '\n') prevStart--;
        std::string prevLine = doc.substr((size_t)prevStart, (size_t)(prevEnd - prevStart));
        if (!ccIsLikelyBase64CertLine(prevLine)) break;
        blockStart = prevStart;
        probeStart = prevStart;
    }

    intptr_t blockEnd = curLineEnd;
    intptr_t probeEnd = curLineEnd;
    while (probeEnd < (intptr_t)doc.size()) {
        intptr_t nextStart = probeEnd;
        if (nextStart < (intptr_t)doc.size() && doc[(size_t)nextStart] == '\n') nextStart++;
        if (nextStart >= (intptr_t)doc.size()) break;
        intptr_t nextEnd = nextStart;
        while (nextEnd < (intptr_t)doc.size() && doc[(size_t)nextEnd] != '\n') nextEnd++;
        std::string nextLine = doc.substr((size_t)nextStart, (size_t)(nextEnd - nextStart));
        if (!ccIsLikelyBase64CertLine(nextLine)) break;
        blockEnd = nextEnd;
        probeEnd = nextEnd;
    }

    std::string block = doc.substr((size_t)blockStart, (size_t)(blockEnd - blockStart));
    NSString *text = [[NSString alloc] initWithBytes:block.data() length:block.size() encoding:NSUTF8StringEncoding];
    if (!text || text.length == 0) return nil;
    NSArray<NSString *> *parts = [text componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *b64 = [parts componentsJoinedByString:@""];
    if (b64.length == 0) return nil;
    return [NSString stringWithFormat:@"<ds:X509Certificate>%@</ds:X509Certificate>", b64];
}

static bool ccFixDirectoryPermissions(NSString *path, NSString **errorText) {
    return ccRunTask(@"/bin/chmod", @[@"-R", @"u+w", path], errorText);
}

// Ceiling on what a single .gz is allowed to expand to. gzip reaches ~1000:1 on
// compressible input, so an attacker-supplied member can name any size it likes.
// Overridable so the test harness can exercise the ceiling without writing 2 GB.
#ifndef CC_MAX_DECOMPRESSED_BYTES
#define CC_MAX_DECOMPRESSED_BYTES (2ULL * 1024 * 1024 * 1024)
#endif
#ifndef CC_MAX_NESTING_DEPTH
#define CC_MAX_NESTING_DEPTH 50
#endif

static const unsigned long long kCCMaxDecompressedBytes = CC_MAX_DECOMPRESSED_BYTES;
static const NSUInteger         kCCGzipChunkBytes       = 1u << 20;   // 1 MB
static const NSInteger          kCCMaxNestingDepth      = CC_MAX_NESTING_DEPTH;

// The decompressed stream is written straight to disk in bounded chunks. It used
// to be accumulated into one NSData, which put the whole expansion in RAM — and
// this runs inside the editor, so an OOM took every unsaved tab down with it.
static bool ccExtractGzipFile(NSString *archivePath,
                              NSString *outputDir,
                              NSString **errorText) {
    NSString *outName = [[archivePath lastPathComponent] stringByDeletingPathExtension];
    if (outName.length == 0) outName = @"archive.out";
    NSString *outPath = [outputDir stringByAppendingPathComponent:outName];

    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:outputDir withIntermediateDirectories:YES attributes:nil error:nil];

    if (![fm createFileAtPath:outPath contents:nil attributes:nil]) {
        if (errorText) *errorText = [NSString stringWithFormat:@"Failed creating %@", outPath];
        return false;
    }
    NSFileHandle *outFile = [NSFileHandle fileHandleForWritingAtPath:outPath];
    if (!outFile) {
        [fm removeItemAtPath:outPath error:nil];
        if (errorText) *errorText = [NSString stringWithFormat:@"Failed opening %@ for writing", outPath];
        return false;
    }

    NSTask *task = [[NSTask alloc] init];
    task.launchPath = @"/usr/bin/gzip";
    task.arguments = @[@"-dc", archivePath];
    NSPipe *outPipe = [NSPipe pipe];
    NSPipe *errPipe = [NSPipe pipe];
    task.standardOutput = outPipe;
    task.standardError = errPipe;

    @try {
        [task launch];
    } @catch (NSException *ex) {
        [outFile closeFile];
        [fm removeItemAtPath:outPath error:nil];
        if (errorText) *errorText = [NSString stringWithFormat:@"Failed launching gzip: %@", ex.reason ?: @"unknown"];
        return false;
    }

    // stderr drained concurrently so gzip can never block writing diagnostics.
    __block NSData *errData = nil;
    dispatch_semaphore_t errDone = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            errData = [[errPipe fileHandleForReading] readDataToEndOfFile];
        }
        dispatch_semaphore_signal(errDone);
    });

    NSFileHandle *outRead = [outPipe fileHandleForReading];
    unsigned long long total = 0;
    // The pool below drains every iteration to bound memory, so a message built
    // inside it is retained by hand to outlive the loop and reach the caller.
    NSString *failure = nil;   // +1 while set; autoreleased once past the loop

    while (!failure) {
        @autoreleasepool {
            NSData *chunk = nil;
            @try {
                chunk = [outRead readDataOfLength:kCCGzipChunkBytes];
            } @catch (NSException *ex) {
                failure = [NSString stringWithFormat:@"Read error while decompressing %@: %@",
                            [archivePath lastPathComponent], ex.reason ?: @"unknown"];
                break;
            }
            if (chunk.length == 0) break;               // EOF

            total += (unsigned long long)chunk.length;
            if (total > kCCMaxDecompressedBytes) {
                failure = [NSString stringWithFormat:
                            @"Refusing to expand %@: output exceeds %llu MB (possible decompression bomb).",
                            [archivePath lastPathComponent],
                            kCCMaxDecompressedBytes / (1024ULL * 1024ULL)];
                break;
            }
            @try {
                [outFile writeData:chunk];
            } @catch (NSException *ex) {
                failure = [NSString stringWithFormat:@"Failed writing %@: %@",
                            outPath, ex.reason ?: @"unknown"];
                break;
            }
        }
    }

    if (failure) [task terminate];
    [outRead closeFile];
    [task waitUntilExit];
    dispatch_semaphore_wait(errDone, DISPATCH_TIME_FOREVER);
    [outFile closeFile];

    if (failure) {
        [fm removeItemAtPath:outPath error:nil];        // our own partial output, not user data
        if (errorText) *errorText = failure;
        return false;
    }

    if (task.terminationStatus != 0) {
        [fm removeItemAtPath:outPath error:nil];
        NSString *stderrStr = [[NSString alloc] initWithData:(errData ?: [NSData data])
                                                    encoding:NSUTF8StringEncoding];
        if (stderrStr.length == 0) stderrStr = @"gzip failed";
        if (errorText) *errorText = stderrStr;
        return false;
    }
    return true;
}

static bool ccExtractArchiveToDirectory(NSString *archivePath,
                                        NSString *outputDir,
                                        NSString **errorText) {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:outputDir withIntermediateDirectories:YES attributes:nil error:nil];

    NSString *lower = [archivePath lowercaseString];
    if ([lower hasSuffix:@".zip"]) {
        return ccRunTask(@"/usr/bin/ditto", @[@"-x", @"-k", archivePath, outputDir], errorText);
    }
    if ([lower hasSuffix:@".tar"] || [lower hasSuffix:@".tar.gz"] || [lower hasSuffix:@".tgz"]) {
        return ccRunTask(@"/usr/bin/tar", @[@"-xf", archivePath, @"-C", outputDir], errorText);
    }
    if ([lower hasSuffix:@".gz"] && ![lower hasSuffix:@".tar.gz"] && ![lower hasSuffix:@".tgz"]) {
        return ccExtractGzipFile(archivePath, outputDir, errorText);
    }

    NSArray<NSArray<NSString *> *> *candidates = @[
        @[@"/opt/homebrew/bin/7z", @"x", @"-y", [@"-o" stringByAppendingString:outputDir], archivePath],
        @[@"/usr/local/bin/7z", @"x", @"-y", [@"-o" stringByAppendingString:outputDir], archivePath],
        @[@"/usr/bin/7z", @"x", @"-y", [@"-o" stringByAppendingString:outputDir], archivePath],
        @[@"/opt/homebrew/bin/unar", @"-q", @"-o", outputDir, archivePath],
        @[@"/usr/local/bin/unar", @"-q", @"-o", outputDir, archivePath],
        @[@"/usr/bin/unar", @"-q", @"-o", outputDir, archivePath],
        @[@"/usr/bin/bsdtar", @"-xf", archivePath, @"-C", outputDir],
    ];

    NSString *lastErr = nil;
    for (NSArray<NSString *> *cmd in candidates) {
        if (cmd.count < 1) continue;
        NSString *tool = cmd[0];
        NSArray<NSString *> *args = (cmd.count > 1) ? [cmd subarrayWithRange:NSMakeRange(1, cmd.count - 1)] : @[];
        NSString *err = nil;
        if (ccRunTask(tool, args, &err)) return true;
        lastErr = err;
    }

    if (errorText) *errorText = lastErr ?: @"No suitable extractor tool found";
    return false;
}

// Highlight entry
struct HighlightEntry {
    std::string pattern;
    int         styleIndex;
    bool        enabled;
    double      ts;
};

// Global state
static std::string g_configPath;
static std::vector<HighlightEntry>                  gHighlights;
static std::unordered_map<int, std::set<intptr_t>>  gIndicatorStarts;
static std::atomic<int>                             gApplyTicket{0};
static bool                                         gCiscoNativeLanguageEnabled = false;
static bool                                         gAutoRotateColor = true;
static uintptr_t                                    gLastParsedHandle = 0;
static intptr_t                                     gLastParsedLineStart = -1;
static std::string                                  gLastParsedLineText;
static bool                                         gCallTipsEnabled = true;
static bool                                         gAutoLanguageHint = false;
// What to do with the original archive after a successful extraction:
// 0 = move to Trash (default), 1 = delete permanently, 2 = keep.
static int                                          gExtractSourceAction = 0;
// Diagnostics ([debug] lines and "detected but not parsed" notes) are hidden unless enabled.
static bool                                         gShowDiagnostics = false;

static bool ccIsDiagnosticLine(NSString *line) {
    return [line hasPrefix:@"[debug]"] ||
           [line containsString:@"markers detected (use Parse"] ||
           [line containsString:@"Certificate-like content detected but could not decode"];
}
static uintptr_t                                    gLastCaretHandle = 0;
static intptr_t                                     gLastCaretLineNum = -1;

// Residual Cisco overlay cleaner. Native Cisco coloring now comes from the UDL.
static const int CC_NUM_STYLES = 7;
static const int CC_IND_BASE   = 30;

// Scintilla helpers
static NppHandle curScintilla() {
    int which = -1;
    g_nppData._sendMessage(g_nppData._nppHandle,
                           NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&which);
    if (which == -1) return g_nppData._scintillaMainHandle;
    return (which == 0) ? g_nppData._scintillaMainHandle
                        : g_nppData._scintillaSecondHandle;
}

static intptr_t sci(NppHandle h, uint32_t msg,
                    uintptr_t w = 0, intptr_t l = 0) {
    return g_nppData._sendMessage(h, msg, w, l);
}

// ── host ID layout ───────────────────────────────────────────────────────
// Legacy hosts (NPPM_GETBOOKMARKID == 24) leave the kStyleIndicator slots
// free enough that the shipped 10-indicator spread works; keep it there.
// Hosts with the remapped Windows-parity layout (GETBOOKMARKID == 20) own
// 21-26 and 28-31, so there ALL ten styles multiplex onto ONE allocated
// indicator via SC_INDICFLAG_VALUEFORE — the fill *value* carries the
// style's color (| SC_INDICVALUEBIT); box style and alphas are shared,
// which they already are across the palette, so it renders identically.
// Everywhere else in this file "ind" stays the LOGICAL per-style slot
// (kStyleIndicator[i]); only the three functions below translate it.
static bool sLayoutResolved = false;
static bool sRemappedLayout = false;
static int  sMuxIndicator   = -1;

static bool remappedLayout() {
    if (sLayoutResolved) return sRemappedLayout;
    sLayoutResolved = true;
    sRemappedLayout = g_nppData._sendMessage(g_nppData._nppHandle,
                                             NPPM_GETBOOKMARKID, 0, 0) == 20;
    if (sRemappedLayout) {
        int id = -1;
        if (g_nppData._sendMessage(g_nppData._nppHandle, NPPM_ALLOCATEINDICATOR,
                                   1, (intptr_t)&id) && id > 0)
            sMuxIndicator = id;
        else
            sMuxIndicator = 27;   // pool exhausted: the one unowned new-layout slot
    }
    return sRemappedLayout;
}

// Style color for a logical style slot; -1 when `ind` is not a style slot
// (e.g. the CC overlay slots), which in remapped mode must never be touched —
// those numbers belong to the host there.
static int colorForStyleSlot(int ind) {
    for (int i = 0; i < MAX_STYLES; i++)
        if (kStyleIndicator[i] == ind) return kStyleColor[i];
    return -1;
}

// ── Solid highlight (inverted text) ──────────────────────────────────────
// Off ("Subtle", the default): translucent box drawn over the text.
// On ("Solid"): opaque box drawn UNDER the text, plus two INDIC_TEXTFORE indicators that
// recolor the text white or dark depending on the style color's luminance. Those two
// indicators come from the host's allocator; if it cannot supply them, Solid is skipped
// and the subtle look is used.
static bool gSolidHighlight = true;
static bool sTextResolved   = false;
static int  sTextLight      = -1;   // text recolored white
static int  sTextDark       = -1;   // text recolored dark

static bool solidActive() {
    if (!gSolidHighlight) return false;
    if (!sTextResolved) {
        sTextResolved = true;
        int id = -1;
        if (g_nppData._sendMessage(g_nppData._nppHandle, NPPM_ALLOCATEINDICATOR,
                                   2, (intptr_t)&id) && id > 0) {
            sTextLight = id;
            sTextDark  = id + 1;
        }
    }
    return sTextLight >= 0;
}

// bgr is a color stored as r | g<<8 | b<<16, as in kStyleColor.
static bool styleWantsDarkText(int bgr) {
    int r = bgr & 0xFF, g = (bgr >> 8) & 0xFF, b = (bgr >> 16) & 0xFF;
    return (299 * r + 587 * g + 114 * b) / 1000 > 150;
}

static int styleIndexForSlot(int ind) {
    for (int i = 0; i < MAX_STYLES; i++)
        if (kStyleIndicator[i] == ind) return i;
    return -1;
}

static void setupTextIndicators(NppHandle h) {
    if (!solidActive()) return;
    sci(h, SCI_INDICSETSTYLE, sTextLight, INDIC_TEXTFORE);
    sci(h, SCI_INDICSETFORE,  sTextLight, 0xFFFFFF);
    sci(h, SCI_INDICSETSTYLE, sTextDark,  INDIC_TEXTFORE);
    sci(h, SCI_INDICSETFORE,  sTextDark,  0x101010);
}

static void setupIndicators(NppHandle h) {
    const bool solid   = solidActive();
    const int  alpha   = solid ? 255 : 115;
    const int  outline = solid ? 255 : 245;
    const int  under   = solid ? 1 : 0;
    setupTextIndicators(h);
    if (remappedLayout()) {
        sci(h, SCI_INDICSETSTYLE,        sMuxIndicator, INDIC_STRAIGHTBOX);
        sci(h, SCI_INDICSETFLAGS,        sMuxIndicator, SC_INDICFLAG_VALUEFORE);
        sci(h, SCI_INDICSETALPHA,        sMuxIndicator, alpha);
        sci(h, SCI_INDICSETOUTLINEALPHA, sMuxIndicator, outline);
        sci(h, SCI_INDICSETUNDER,        sMuxIndicator, under);
        return;
    }
    for (int i = 0; i < MAX_STYLES; i++) {
        int ind = indicatorForStyle(i);
        sci(h, SCI_INDICSETSTYLE,        ind, INDIC_STRAIGHTBOX);
        sci(h, SCI_INDICSETFORE,         ind, kStyleColor[i]);
        sci(h, SCI_INDICSETALPHA,        ind, alpha);
        sci(h, SCI_INDICSETOUTLINEALPHA, ind, outline);
        sci(h, SCI_INDICSETUNDER,        ind, under);
    }
}

static void fillRange(NppHandle h, int ind, intptr_t start, intptr_t len) {
    if (remappedLayout()) {
        int color = colorForStyleSlot(ind);
        if (color < 0) return;                      // not a style slot: never paint
        sci(h, SCI_SETINDICATORCURRENT, sMuxIndicator);
        sci(h, SCI_SETINDICATORVALUE,   (uintptr_t)(color | SC_INDICVALUEBIT));
    } else {
        sci(h, SCI_SETINDICATORCURRENT, ind);
        sci(h, SCI_SETINDICATORVALUE,   1);
    }
    sci(h, SCI_INDICATORFILLRANGE,  start, len);
    if (solidActive()) {
        int si = styleIndexForSlot(ind);
        if (si >= 0) {
            sci(h, SCI_SETINDICATORCURRENT, styleWantsDarkText(kStyleColor[si]) ? sTextDark : sTextLight);
            sci(h, SCI_SETINDICATORVALUE,   1);
            sci(h, SCI_INDICATORFILLRANGE,  start, len);
        }
    }
    gIndicatorStarts[ind].insert(start);
}

static void clearIndicator(NppHandle h, int ind) {
    if (remappedLayout()) {
        int color = colorForStyleSlot(ind);
        if (color < 0) return;      // CC overlay slots: host-owned there, hands off
        // Clear only this style's ranges: walk the mux indicator's runs and
        // clear the ones whose value carries this style's color.
        const intptr_t want = (intptr_t)(color | SC_INDICVALUEBIT);
        intptr_t len = sci(h, SCI_GETLENGTH);
        sci(h, SCI_SETINDICATORCURRENT, sMuxIndicator);
        intptr_t pos = 0;
        while (pos < len) {
            intptr_t v   = sci(h, SCI_INDICATORVALUEAT, sMuxIndicator, pos);
            intptr_t end = sci(h, SCI_INDICATOREND,     sMuxIndicator, pos);
            if (end <= pos) break;
            if (v == want) sci(h, SCI_INDICATORCLEARRANGE, pos, end - pos);
            pos = end;
        }
        gIndicatorStarts[ind].clear();
        return;
    }
    sci(h, SCI_SETINDICATORCURRENT, ind);
    sci(h, SCI_INDICATORCLEARRANGE, 0, sci(h, SCI_GETLENGTH));
    gIndicatorStarts[ind].clear();
}

static void clearAllIndicators(NppHandle h) {
    if (sTextLight >= 0) {   // text-color layer of the Solid style (shared by all styles)
        intptr_t len = sci(h, SCI_GETLENGTH);
        for (int t : {sTextLight, sTextDark}) {
            sci(h, SCI_SETINDICATORCURRENT, t);
            sci(h, SCI_INDICATORCLEARRANGE, 0, len);
        }
    }
    if (remappedLayout()) {
        sci(h, SCI_SETINDICATORCURRENT, sMuxIndicator);
        sci(h, SCI_INDICATORCLEARRANGE, 0, sci(h, SCI_GETLENGTH));
        for (int i = 0; i < MAX_STYLES; i++)
            gIndicatorStarts[indicatorForStyle(i)].clear();
        return;
    }
    for (int i = 0; i < MAX_STYLES; i++)
    clearIndicator(h, indicatorForStyle(i));
}

// Large documents are highlighted only around the visible window.
static void requestDeferredApply(int retriesLeft);
static const intptr_t kLargeDocBytes      = 2 * 1024 * 1024;
static const int      kVisibleMarginLines = 400;
static bool           gRangeLimited       = false;
static intptr_t       gCoveredStart       = 0;
static intptr_t       gCoveredEnd         = 0;
static uintptr_t      gCoveredHandle      = 0;

struct ShTextRange { intptr_t cpMin; intptr_t cpMax; char *lpstrText; };

static std::string getTextRange(NppHandle h, intptr_t start, intptr_t end) {
    if (end <= start) return {};
    std::string buf((size_t)(end - start) + 1, '\0');
    ShTextRange tr = {start, end, buf.data()};
    intptr_t got = sci(h, SCI_GETTEXTRANGE, 0, (intptr_t)&tr);
    if (got < 0) got = 0;
    buf.resize((size_t)got);
    return buf;
}

// Visible lines widened by a margin, snapped to line starts.
static void visibleWindow(NppHandle h, intptr_t docLen,
                          intptr_t &winStart, intptr_t &winEnd,
                          intptr_t &visStart, intptr_t &visEnd) {
    intptr_t lineCount = sci(h, SCI_GETLINECOUNT);
    intptr_t firstDoc  = sci(h, SCI_DOCLINEFROMVISIBLE, (uintptr_t)sci(h, SCI_GETFIRSTVISIBLELINE));
    intptr_t onScreen  = sci(h, SCI_LINESONSCREEN);
    intptr_t lastDoc   = std::min<intptr_t>(firstDoc + onScreen + 1, lineCount);

    auto lineStart = [&](intptr_t ln) -> intptr_t {
        if (ln <= 0) return 0;
        if (ln >= lineCount) return docLen;
        return sci(h, SCI_POSITIONFROMLINE, (uintptr_t)ln);
    };
    visStart = lineStart(firstDoc);
    visEnd   = lineStart(lastDoc);
    winStart = lineStart(firstDoc - kVisibleMarginLines);
    winEnd   = lineStart(lastDoc + kVisibleMarginLines);
}

static std::string getDocumentText(NppHandle h) {
    intptr_t len = sci(h, SCI_GETLENGTH);
    if (len <= 0) return {};
    std::string buf(len + 1, '\0');
    sci(h, SCI_GETTEXT, len + 1, (intptr_t)buf.data());
    buf.resize(len);
    return buf;
}

// JSON persistence
static NSString *colorPalettePath() {
    if (g_configPath.empty()) return nil;
    NSString *base = [[NSString stringWithUTF8String:g_configPath.c_str()] stringByDeletingLastPathComponent];
    return [base stringByAppendingPathComponent:@"SmartHighlight_palette.json"];
}

// ── Folder scoping ───────────────────────────────────────────────────────────
// In "per folder" mode gHighlights holds the active scope's list. Scopes are
// stored in SmartHighlight_scopes.json keyed by real folder path. The global
// list file is left untouched and is used for unsaved/untitled buffers.
static bool        gPerFolderScope = false;
static void loadHighlights();
static std::string gGlobalPath;
static std::string gActiveScope;   // "" = global list

static NSString *scopesPath() {
    if (g_configPath.empty()) return nil;
    NSString *base = [[NSString stringWithUTF8String:g_configPath.c_str()] stringByDeletingLastPathComponent];
    return [base stringByAppendingPathComponent:@"SmartHighlight_scopes.json"];
}

static NSMutableDictionary *ccLoadScopes() {
    NSString *path = scopesPath();
    NSData *data = path ? [NSData dataWithContentsOfFile:path] : nil;
    if (data) {
        id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        id sc = [root isKindOfClass:[NSDictionary class]] ? root[@"scopes"] : nil;
        if ([sc isKindOfClass:[NSDictionary class]]) return [sc mutableCopy];
    }
    return [NSMutableDictionary dictionary];
}

static void ccWriteScopes(NSDictionary *scopes) {
    NSString *path = scopesPath();
    if (!path) return;
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"scopes": scopes}
                                                   options:NSJSONWritingPrettyPrinted error:nil];
    if (data) [data writeToFile:path atomically:YES];
}

static NSArray *ccEntriesToArray(const std::vector<HighlightEntry> &entries) {
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:entries.size()];
    for (const auto &e : entries) {
        [arr addObject:@{@"pattern":    [NSString stringWithUTF8String:e.pattern.c_str()],
                         @"styleIndex": @(e.styleIndex),
                         @"enabled":    @(e.enabled),
                         @"ts":         @(e.ts)}];
    }
    return arr;
}

static std::vector<HighlightEntry> ccArrayToEntries(id arr) {
    std::vector<HighlightEntry> out;
    if (![arr isKindOfClass:[NSArray class]]) return out;
    for (NSDictionary *d in (NSArray *)arr) {
        if (![d isKindOfClass:[NSDictionary class]]) continue;
        NSString *pat = d[@"pattern"];
        if (![pat isKindOfClass:[NSString class]] || pat.length == 0) continue;
        HighlightEntry e;
        e.pattern    = pat.UTF8String;
        e.styleIndex = [d[@"styleIndex"] intValue];
        e.enabled    = [d[@"enabled"] boolValue];
        e.ts         = [d[@"ts"] doubleValue];
        out.push_back(e);
    }
    return out;
}

static void ccSaveActiveScope() {
    NSMutableDictionary *scopes = ccLoadScopes();
    NSString *key = [NSString stringWithUTF8String:gActiveScope.c_str()];
    if (gHighlights.empty()) [scopes removeObjectForKey:key];
    else scopes[key] = ccEntriesToArray(gHighlights);
    ccWriteScopes(scopes);
}

static NSString *ccResolvedHome() {
    return [NSHomeDirectory() stringByResolvingSymlinksInPath];
}

// Folder of the file, or the nearest ancestor that already has saved highlights
// (so extracted sub-folders share the scope of the trace set above them).
static std::string ccResolveScopeForPath(NSString *filePath, NSDictionary *scopes) {
    NSString *dir = [[filePath stringByDeletingLastPathComponent] stringByResolvingSymlinksInPath];
    NSString *home = ccResolvedHome();
    NSString *cur = dir;
    while (cur.length > 1 && ![cur isEqualToString:home]) {
        id a = scopes[cur];
        if ([a isKindOfClass:[NSArray class]] && [(NSArray *)a count] > 0)
            return std::string(cur.UTF8String);
        NSString *up = [cur stringByDeletingLastPathComponent];
        if ([up isEqualToString:cur]) break;
        cur = up;
    }
    return std::string(dir.UTF8String);
}

// The header's NPPM_GETFULLCURRENTPATH value is unverified for the macOS host, so
// probe the plausible IDs (header, Windows-style, NPPMSG-based) and remember the
// first one that returns an absolute path.
static uint32_t gPathMsg = 0;
static bool     gPathProbeFailed = false;

static NSString *ccTryPathMessage(uint32_t msg) {
    char buf[4096] = {};
    g_nppData._sendMessage(g_nppData._nppHandle, msg, sizeof(buf) - 1, (intptr_t)buf);
    if (buf[0] != '/') return nil;
    return [NSString stringWithUTF8String:buf];
}

static NSString *ccCurrentFilePath() {
    if (gPathMsg) {
        NSString *p = ccTryPathMessage(gPathMsg);
        if (p) return p;
    }
    static const uint32_t kCandidates[] = {
        NPPM_GETFULLCURRENTPATH,   // header value
        4025,                      // Windows: RUNCOMMAND_USER + FULL_CURRENT_PATH
        2062,                      // NPPMSG + 38
        2059,                      // NPPMSG + 35
    };
    for (uint32_t m : kCandidates) {
        NSString *p = ccTryPathMessage(m);
        if (p) { gPathMsg = m; gPathProbeFailed = false; return p; }
    }
    gPathProbeFailed = true;
    return nil;
}

// Returns true when the active scope changed and gHighlights was reloaded.
static bool ccActivateScopeForCurrentBuffer() {
    std::string target;
    if (gPerFolderScope) {
        NSString *p = ccCurrentFilePath();
        if (p) target = ccResolveScopeForPath(p, ccLoadScopes());
    }
    if (target == gActiveScope) return false;
    gActiveScope = target;
    if (target.empty()) {
        gHighlights.clear();
        loadHighlights();
    } else {
        NSString *key = [NSString stringWithUTF8String:target.c_str()];
        gHighlights = ccArrayToEntries(ccLoadScopes()[key]);
    }
    return true;
}

// Merge the active scope into its parent folder's scope.
static bool ccPromoteScopeToParent() {
    if (!gPerFolderScope || gActiveScope.empty()) return false;
    NSString *cur = [NSString stringWithUTF8String:gActiveScope.c_str()];
    NSString *up = [cur stringByDeletingLastPathComponent];
    if (up.length <= 1 || [up isEqualToString:cur] || [up isEqualToString:ccResolvedHome()]) return false;

    NSMutableDictionary *scopes = ccLoadScopes();
    std::vector<HighlightEntry> merged = ccArrayToEntries(scopes[up]);
    for (const auto &e : gHighlights) {
        bool dup = false;
        for (auto &m : merged)
            if (m.pattern == e.pattern && m.styleIndex == e.styleIndex) { dup = true; break; }
        if (!dup) merged.push_back(e);
    }
    [scopes removeObjectForKey:cur];
    scopes[up] = ccEntriesToArray(merged);
    ccWriteScopes(scopes);
    gActiveScope = std::string(up.UTF8String);
    gHighlights = merged;
    return true;
}

static NSString *ccScopeLabelText() {
    if (!gPerFolderScope) return @"Scope: Global (all files)";
    if (gActiveScope.empty())
        return gPathProbeFailed ? @"Scope: Global (host returned no file path)"
                                : @"Scope: Global (unsaved buffer)";
    NSString *p = [NSString stringWithUTF8String:gActiveScope.c_str()];
    NSArray<NSString *> *c = p.pathComponents;
    NSString *tail = c.count >= 2
        ? [NSString stringWithFormat:@"%@/%@", c[c.count - 2], c[c.count - 1]]
        : p;
    return [@"Scope: " stringByAppendingString:tail];
}

static NSString *settingsPath() {
    if (g_configPath.empty()) return nil;
    NSString *base = [[NSString stringWithUTF8String:g_configPath.c_str()] stringByDeletingLastPathComponent];
    return [base stringByAppendingPathComponent:@"SmartHighlight_settings.json"];
}

static void saveSettings() {
    NSString *path = settingsPath();
    if (!path) return;
    NSDictionary *d = @{@"autoRotateColor": @(gAutoRotateColor),
                        @"callTips": @(gCallTipsEnabled),
                        @"autoLanguageHint": @(gAutoLanguageHint),
                        @"perFolderScope": @(gPerFolderScope),
                        @"extractSourceAction": @(gExtractSourceAction),
                        @"showDiagnostics": @(gShowDiagnostics),
                        @"solidHighlight": @(gSolidHighlight)};
    NSData *data = [NSJSONSerialization dataWithJSONObject:d options:NSJSONWritingPrettyPrinted error:nil];
    if (data) [data writeToFile:path atomically:YES];
}

static void loadSettings() {
    NSString *path = settingsPath();
    if (!path) return;
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return;
    NSDictionary *d = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![d isKindOfClass:[NSDictionary class]]) return;
    if (d[@"autoRotateColor"])   gAutoRotateColor  = [d[@"autoRotateColor"] boolValue];
    if (d[@"callTips"])          gCallTipsEnabled   = [d[@"callTips"] boolValue];
    if (d[@"autoLanguageHint"])  gAutoLanguageHint  = [d[@"autoLanguageHint"] boolValue];
    if (d[@"perFolderScope"])    gPerFolderScope    = [d[@"perFolderScope"] boolValue];
    if (d[@"showDiagnostics"])   gShowDiagnostics  = [d[@"showDiagnostics"] boolValue];
    if (d[@"solidHighlight"])    gSolidHighlight   = [d[@"solidHighlight"] boolValue];
    if (d[@"extractSourceAction"]) {
        int a = [d[@"extractSourceAction"] intValue];
        gExtractSourceAction = (a >= 0 && a <= 2) ? a : 0;
    }
}

static void savePalette() {
    NSString *path = colorPalettePath();
    if (!path) return;
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:MAX_STYLES];
    for (int i = 0; i < MAX_STYLES; i++) {
        int c = kStyleColor[i];
        [arr addObject:@{
            @"r": @(c & 0xFF),
            @"g": @((c >> 8) & 0xFF),
            @"b": @((c >> 16) & 0xFF),
        }];
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:arr options:NSJSONWritingPrettyPrinted error:nil];
    if (data) [data writeToFile:path atomically:YES];
}

static void loadPalette() {
    NSString *path = colorPalettePath();
    if (!path) return;
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return;
    NSArray *arr = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![arr isKindOfClass:[NSArray class]] || arr.count < MAX_STYLES) return;
    for (int i = 0; i < MAX_STYLES; i++) {
        NSDictionary *d = arr[i];
        if (![d isKindOfClass:[NSDictionary class]]) continue;
        int r = [d[@"r"] intValue], g = [d[@"g"] intValue], b = [d[@"b"] intValue];
        kStyleColor[i] = rgb(r, g, b);
    }
}

static void loadHighlights();

static void saveHighlights() {
    if (gPerFolderScope && !gActiveScope.empty() && g_configPath == gGlobalPath) {
        ccSaveActiveScope();
        return;
    }
    @autoreleasepool {
        NSMutableArray *arr = [NSMutableArray arrayWithCapacity:gHighlights.size()];
        for (const auto &e : gHighlights) {
            [arr addObject:@{
                @"pattern":    [NSString stringWithUTF8String:e.pattern.c_str()],
                @"styleIndex": @(e.styleIndex),
                @"enabled":    @(e.enabled),
                @"ts":         @(e.ts),
            }];
        }
        NSDictionary *root = @{@"highlights": arr};
        NSError *err = nil;
        NSData *data = [NSJSONSerialization dataWithJSONObject:root
                                                       options:NSJSONWritingPrettyPrinted
                                                         error:&err];
        if (!err && data) {
            NSString *path = [NSString stringWithUTF8String:g_configPath.c_str()];
            [data writeToFile:path atomically:YES];
        }
    }
}

static void loadHighlights() {
    @autoreleasepool {
        NSString *path = [NSString stringWithUTF8String:g_configPath.c_str()];
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data) return;
        NSError *err = nil;
        id root = [NSJSONSerialization JSONObjectWithData:data
                                                  options:0
                                                    error:&err];
        if (err || ![root isKindOfClass:[NSDictionary class]]) return;
        NSArray *arr = ((NSDictionary *)root)[@"highlights"];
        if (![arr isKindOfClass:[NSArray class]]) return;
        gHighlights.clear();
        for (NSDictionary *d in arr) {
            if (![d isKindOfClass:[NSDictionary class]]) continue;
            NSString *pat = d[@"pattern"];
            if (![pat isKindOfClass:[NSString class]]) continue;
            HighlightEntry e;
            e.pattern    = pat.UTF8String;
            e.styleIndex = [d[@"styleIndex"] intValue];
            e.enabled    = [d[@"enabled"] boolValue];
            e.ts         = [d[@"ts"] doubleValue];
            if (!e.pattern.empty())
                gHighlights.push_back(e);
        }
    }
}

static void exportToPath(const std::string &path) {
    std::string saved = g_configPath;
    g_configPath = path;
    saveHighlights();
    g_configPath = saved;
}

static void importFromPath(const std::string &path) {
    std::string saved = g_configPath;
    g_configPath = path;
    loadHighlights();
    g_configPath = saved;
}

static bool isSimpleLiteralPattern(const std::string &pattern) {
    static const std::string regexMeta = "\\.^$|?*+()[]{}";
    return pattern.find_first_of(regexMeta) == std::string::npos;
}

static bool decodeEscapedLiteralPattern(const std::string &pattern,
                                        std::string &outLiteral) {
    outLiteral.clear();
    if (pattern.empty()) return false;

    auto isRegexMeta = [](char c) {
        switch (c) {
            case '\\': case '.': case '^': case '$': case '|':
            case '?': case '*': case '+': case '(': case ')':
            case '[': case ']': case '{': case '}':
                return true;
            default:
                return false;
        }
    };

    auto canBeEscapedLiteralChar = [&](char c) {
        if (isRegexMeta(c)) return true;
        if (c == '-' || c == '#' || c == ',') return true;
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r') return true;
        return false;
    };

    outLiteral.reserve(pattern.size());
    for (size_t i = 0; i < pattern.size(); ++i) {
        char c = pattern[i];
        if (c == '\\') {
            if (i + 1 >= pattern.size()) return false;
            char next = pattern[++i];
            if (!canBeEscapedLiteralChar(next)) return false;
            outLiteral.push_back(next);
            continue;
        }
        if (isRegexMeta(c)) return false;
        outLiteral.push_back(c);
    }
    return !outLiteral.empty();
}

static void collectRangesForPattern(const std::string &doc,
                                    const std::string &pattern,
                                    std::vector<std::pair<intptr_t, intptr_t>> &ranges) {
    if (doc.empty() || pattern.empty()) return;

    if (isSimpleLiteralPattern(pattern)) {
        size_t pos = 0;
        while ((pos = doc.find(pattern, pos)) != std::string::npos) {
            ranges.push_back({(intptr_t)pos, (intptr_t)pattern.size()});
            pos += pattern.size();
        }
        return;
    }

    std::string literal;
    if (decodeEscapedLiteralPattern(pattern, literal)) {
        size_t pos = 0;
        while ((pos = doc.find(literal, pos)) != std::string::npos) {
            ranges.push_back({(intptr_t)pos, (intptr_t)literal.size()});
            pos += literal.size();
        }
        return;
    }

    try {
        std::regex re(pattern, std::regex_constants::ECMAScript |
                               std::regex_constants::optimize);
        auto it  = std::sregex_iterator(doc.begin(), doc.end(), re);
        auto end = std::sregex_iterator();
        for (; it != end; ++it)
            ranges.push_back({(intptr_t)it->position(), (intptr_t)it->length()});
    } catch (...) {}
}

static void ccClearNativeLanguageFromCurrentDocument() {
    NppHandle h = curScintilla();
    if (!h) return;
    for (int i = 0; i < CC_NUM_STYLES; i++)
        clearIndicator(h, CC_IND_BASE + i);
}

static void applyAllHighlights();

static void applySingleHighlight(int indicator, const std::string &pattern) {
    NppHandle h = curScintilla();
    if (!h || pattern.empty()) return;
    setupIndicators(h);

    if (sci(h, SCI_GETLENGTH) > kLargeDocBytes) {
        applyAllHighlights();
        return;
    }

    std::string doc = getDocumentText(h);
    if (doc.empty()) return;

    std::vector<std::pair<intptr_t, intptr_t>> ranges;
    collectRangesForPattern(doc, pattern, ranges);
    for (const auto &r : ranges)
        fillRange(h, indicator, r.first, r.second);
}

// Async apply all enabled highlights to current doc
static void applyAllHighlights() {
    NppHandle h = curScintilla();
    if (!h) return;
    setupIndicators(h);
    clearAllIndicators(h);

    struct Job { int ind; std::string pattern; };
    auto jobs = std::make_shared<std::vector<Job>>();
    for (const auto &e : gHighlights) {
        if (!e.enabled) continue;
        jobs->push_back({indicatorForStyle(e.styleIndex), e.pattern});
    }
    if (jobs->empty()) return;

    auto docPtr = std::make_shared<std::string>();
    intptr_t docLen = sci(h, SCI_GETLENGTH);
    intptr_t base = 0;
    if (docLen > kLargeDocBytes) {
        intptr_t vs, ve;
        visibleWindow(h, docLen, base, gCoveredEnd, vs, ve);
        gCoveredStart  = base;
        gCoveredHandle = (uintptr_t)h;
        gRangeLimited  = true;
        *docPtr = getTextRange(h, gCoveredStart, gCoveredEnd);
    } else {
        gRangeLimited = false;
        *docPtr = getDocumentText(h);
    }
    if (docPtr->empty()) return;

    int ticket = gApplyTicket.fetch_add(1) + 1;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        using Range = std::pair<intptr_t, intptr_t>;
        std::vector<std::pair<int, std::vector<Range>>> results;

        for (const auto &job : *jobs) {
            if (ticket != gApplyTicket.load()) return;
            std::vector<Range> ranges;
            collectRangesForPattern(*docPtr, job.pattern, ranges);
            if (!ranges.empty())
                results.push_back({job.ind, std::move(ranges)});
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            if (ticket != gApplyTicket.load()) return;
            for (const auto &r : results)
                for (const auto &range : r.second)
                    fillRange(h, r.first, range.first + base, range.second);
        });
    });
}

// Re-apply when the user scrolls outside the highlighted window of a large doc.
static void ccMaybeRefreshForScroll(NppHandle h) {
    if (!gRangeLimited || !h) return;
    intptr_t docLen = sci(h, SCI_GETLENGTH);
    if (docLen <= kLargeDocBytes) return;
    intptr_t ws, we, vs, ve;
    visibleWindow(h, docLen, ws, we, vs, ve);
    bool differentView = (gCoveredHandle != (uintptr_t)h);
    bool needLeft  = vs < gCoveredStart && gCoveredStart > 0;
    bool needRight = ve > gCoveredEnd && gCoveredEnd < docLen;
    if (differentView || needLeft || needRight)
        requestDeferredApply(1);
}

// Navigation
static void gotoHighlight(bool forward, int onlyStyleIndex = -1) {
    NppHandle h = curScintilla();
    if (!h) return;

    std::vector<intptr_t> starts;
    for (int i = 0; i < MAX_STYLES; i++) {
        if (onlyStyleIndex >= 0 && i != onlyStyleIndex) continue;
        auto it = gIndicatorStarts.find(indicatorForStyle(i));
        if (it != gIndicatorStarts.end())
            for (intptr_t s : it->second)
                starts.push_back(s);
    }
    if (starts.empty()) return;
    std::sort(starts.begin(), starts.end());

    intptr_t cur = sci(h, SCI_GETCURRENTPOS);
    intptr_t target;
    if (forward) {
        auto it = std::upper_bound(starts.begin(), starts.end(), cur);
        target  = (it == starts.end()) ? starts.front() : *it;
    } else {
        auto it = std::lower_bound(starts.begin(), starts.end(), cur);
        if (it == starts.begin()) target = starts.back();
        else                      target = *std::prev(it);
    }
    sci(h, SCI_GOTOPOS, target);
    sci(h, SCI_SCROLLCARET);
}

static bool gotoPatternHighlight(bool forward, const std::string &pattern) {
    NppHandle h = curScintilla();
    if (!h || pattern.empty()) return false;

    std::string doc = getDocumentText(h);
    if (doc.empty()) return false;

    std::vector<std::pair<intptr_t, intptr_t>> ranges;
    collectRangesForPattern(doc, pattern, ranges);
    if (ranges.empty()) return false;

    std::vector<intptr_t> starts;
    starts.reserve(ranges.size());
    for (const auto &r : ranges)
        starts.push_back(r.first);
    std::sort(starts.begin(), starts.end());

    intptr_t cur = sci(h, SCI_GETCURRENTPOS);
    intptr_t target;
    if (forward) {
        auto it = std::upper_bound(starts.begin(), starts.end(), cur);
        target = (it == starts.end()) ? starts.front() : *it;
    } else {
        auto it = std::lower_bound(starts.begin(), starts.end(), cur);
        if (it == starts.begin()) target = starts.back();
        else                      target = *std::prev(it);
    }

    sci(h, SCI_GOTOPOS, target);
    sci(h, SCI_SCROLLCARET);
    return true;
}

// ── Named presets ────────────────────────────────────────────────────────────
// User presets live as .cch files in <plugins config dir>/SmartHighlight_presets/.
struct BuiltinPreset {
    const char *name;
    std::vector<std::pair<std::string, int>> items;   // pattern, style index
};

static const std::vector<BuiltinPreset> &ccBuiltinPresets() {
    static const std::vector<BuiltinPreset> kPresets = {
        {"SIP / CUCM signaling", {
            {"INVITE", 0}, {"REGISTER", 1}, {"BYE", 2}, {"CANCEL", 8},
            {"SIP/2\\.0 [45][0-9][0-9]", 8}, {"Reason: Q\\.850", 4},
            {"Call-ID", 5}, {"User-Agent", 3}}},
        {"Errors and failures", {
            {"ERROR", 8}, {"Error", 8}, {"Failed", 2}, {"failed", 2},
            {"Exception", 8}, {"timeout", 4}, {"Timeout", 4},
            {"SdlError", 9}, {"AppError", 9}}},
        {"Media and DTMF", {
            {"party1DTMF", 0}, {"party2DTMF", 6}, {"MTPInsertionReason", 4},
            {"MTPNeededDueToDTMFCapMismatch", 8}, {"telephone-event", 5},
            {"m=audio", 1}, {"KPML", 2}}},
        {"SAML / SSO", {
            {"AuthnRequest", 0}, {"InResponseTo", 1}, {"SingleSignOnService", 2},
            {"AssertionConsumerService", 6}, {"X509Certificate", 4},
            {"idpEntityID", 5}, {"spEntityID", 7}}},
    };
    return kPresets;
}

static NSString *ccPresetsDir() {
    if (g_configPath.empty()) return nil;
    NSString *base = [[NSString stringWithUTF8String:g_configPath.c_str()] stringByDeletingLastPathComponent];
    return [base stringByAppendingPathComponent:@"SmartHighlight_presets"];
}

static NSArray<NSString *> *ccUserPresetNames() {
    NSString *dir = ccPresetsDir();
    if (!dir) return @[];
    NSArray<NSString *> *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSString *f in files) {
        if ([[f pathExtension] caseInsensitiveCompare:@"cch"] == NSOrderedSame)
            [names addObject:[f stringByDeletingPathExtension]];
    }
    return [names sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
}

static NSString *ccPresetPath(NSString *name) {
    NSString *dir = ccPresetsDir();
    if (!dir || name.length == 0) return nil;
    return [dir stringByAppendingPathComponent:[name stringByAppendingPathExtension:@"cch"]];
}

static NSString *ccSanitizePresetName(NSString *raw) {
    NSMutableCharacterSet *ok = [[NSCharacterSet alphanumericCharacterSet] mutableCopy];
    [ok addCharactersInString:@" -_."];
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < raw.length; i++) {
        unichar c = [raw characterAtIndex:i];
        if ([ok characterIsMember:c]) [out appendFormat:@"%C", c];
    }
    NSString *trimmed = [out stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([trimmed hasPrefix:@"."]) trimmed = [trimmed substringFromIndex:1];
    return trimmed.length ? trimmed : nil;
}

// Merge incoming entries into the working list; returns the number actually added.
static int ccMergeEntries(const std::vector<HighlightEntry> &incoming, bool replace) {
    if (replace) gHighlights.clear();
    int added = 0;
    for (const auto &in : incoming) {
        bool dup = false;
        for (auto &e : gHighlights) {
            if (e.pattern == in.pattern && e.styleIndex == in.styleIndex) {
                e.enabled = true;
                dup = true;
                break;
            }
        }
        if (!dup) { gHighlights.push_back(in); added++; }
    }
    saveHighlights();
    return added;
}

static std::vector<HighlightEntry> ccEntriesFromBuiltin(const BuiltinPreset &p) {
    std::vector<HighlightEntry> out;
    for (const auto &it : p.items) {
        HighlightEntry e;
        e.pattern    = it.first;
        e.styleIndex = it.second;
        e.enabled    = true;
        e.ts         = (double)std::time(nullptr);
        out.push_back(e);
    }
    return out;
}

static std::vector<HighlightEntry> ccEntriesFromFile(NSString *path, bool *ok) {
    std::vector<HighlightEntry> saved = gHighlights;
    gHighlights.clear();
    importFromPath(path.UTF8String);
    std::vector<HighlightEntry> loaded = gHighlights;
    gHighlights = saved;
    if (ok) *ok = !loaded.empty();
    return loaded;
}

// Custom NSTableView that handles DEL key for deleting rows
@interface CustomHighlightTableView : NSTableView
@property (assign) NSObject *deleteDelegate;
@end

@implementation CustomHighlightTableView
- (void)keyDown:(NSEvent *)event {
    NSUInteger flags = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    
    // Check for Delete key (keyCode 51)
    if (event.keyCode == 51 && flags == 0) {
        if (self.deleteDelegate && [self.deleteDelegate respondsToSelector:@selector(actionDelete:)]) {
            [self.deleteDelegate performSelector:@selector(actionDelete:) withObject:nil];
        }
        return;
    }
    
    [super keyDown:event];
}
@end

// Panel controller
@interface CCPanelController : NSObject
    <NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate>

@property (strong) NSPanel            *panel;
@property (strong) NSView             *dockView;
@property (strong) NSTableView        *tableView;
@property (strong) NSPopUpButton      *colorDropdown;
@property (strong) NSButton           *btnAdd, *btnDelete, *btnNew;
@property (strong) NSButton           *btnSelAll, *btnUnselAll;
@property (strong) NSButton           *btnRefresh;
@property (strong) NSButton           *btnPrev, *btnNext;
@property (strong) NSButton           *btnOpen, *btnSave;
@property (strong) NSButton           *btnDebugParse, *btnDebugClear;
@property (strong) NSButton           *btnDebugWrap;
@property (strong) NSButton           *btnSamlFormat;
@property (strong) NSButton           *btnExtractNested;
@property (strong) NSButton           *btnSettings;
@property (strong) NSButton           *btnPresets;
@property (strong) NSTextField        *scopeLabel;
@property (strong) NSPopover          *settingsPopover;
@property (strong) NSTextView         *debugTextView;
@property (assign) BOOL               debugWrapEnabled;

- (void)show;
- (NSView *)panelViewForDocking;
- (void)reloadTable;
- (int)selectedStyleIndex;
- (NSButton *)makeIconButton:(NSString *)symbol
                                        fallback:(NSString *)fallback
                                            action:(SEL)sel
                                                 tip:(NSString *)tip;
- (void)appendDebugLine:(NSString *)line;
- (void)appendParserSeparator:(NSString *)tag;
- (void)appendParserSection:(NSString *)tag title:(NSString *)title;
- (void)appendParserField:(NSString *)tag key:(NSString *)key value:(NSString *)value;
- (void)updateDebugWrapUI;
- (BOOL)autoParseRelevantAtPosition:(intptr_t)pos inHandle:(NppHandle)h;
- (void)addHighlightWithStyle:(int)styleIdx rotate:(BOOL)rotate;
- (void)refreshScopeUI;
- (void)quickHighlight:(NSMenuItem *)item;
- (void)loadBuiltinPresetIndex:(NSInteger)idx replace:(BOOL)replace;
- (void)loadUserPresetNamed:(NSString *)name replace:(BOOL)replace;
- (void)saveCurrentAsPresetNamed:(NSString *)name;
@end

@implementation CCPanelController

- (instancetype)init {
    self = [super init];
    if (self) [self buildPanel];
    return self;
}

- (void)buildPanel {
    NSRect fr = NSMakeRect(120, 120, 420, 620);
    _panel = [[NSPanel alloc]
              initWithContentRect:fr
                          styleMask:NSWindowStyleMaskUtilityWindow |
                                    NSWindowStyleMaskTitled |
                                    NSWindowStyleMaskClosable |
                                    NSWindowStyleMaskResizable
                          backing:NSBackingStoreBuffered
                            defer:NO];
    _panel.title = @"SmartHighlight";
    _panel.delegate = self;
    _panel.hidesOnDeactivate = NO;
    _panel.floatingPanel = YES;
    _panel.releasedWhenClosed = NO;
    _panel.hasShadow = YES;
    _panel.backgroundColor = [NSColor windowBackgroundColor];
    _panel.level = NSFloatingWindowLevel;
    _panel.minSize = NSMakeSize(320, 420);
    _panel.movableByWindowBackground = YES;
    [_panel setFrameAutosaveName:@"SmartHighlightPanelFrame"];

    NSView *cv = [[NSView alloc] initWithFrame:_panel.contentView.bounds];
    cv.translatesAutoresizingMaskIntoConstraints = NO;
    _panel.contentView = cv;
    _dockView = cv;

    _colorDropdown = [[NSPopUpButton alloc] init];
    _colorDropdown.autoenablesItems = NO;
    _colorDropdown.font = [NSFont systemFontOfSize:11];
    _colorDropdown.translatesAutoresizingMaskIntoConstraints = NO;

    for (int i = 0; i < MAX_STYLES; i++) {
        NSString *colorName = [NSString stringWithUTF8String:kStyleNames[i]];
        NSMutableAttributedString *attrStr =
            [[NSMutableAttributedString alloc] initWithString:@"● "];
        NSColor *itemColor = styleNSColor(i);
        [attrStr addAttribute:NSForegroundColorAttributeName
                        value:itemColor
                        range:NSMakeRange(0, 1)];
        NSAttributedString *nameStr =
            [[NSAttributedString alloc] initWithString:colorName
                                            attributes:@{NSForegroundColorAttributeName: [NSColor labelColor]}];
        [attrStr appendAttributedString:nameStr];

        [_colorDropdown addItemWithTitle:colorName];
        NSMenuItem *item = [_colorDropdown lastItem];
        [item setAttributedTitle:attrStr];
    }
    [_colorDropdown selectItemAtIndex:0];
    [_colorDropdown.widthAnchor constraintGreaterThanOrEqualToConstant:110].active = YES;

    _btnSettings = [self makeIconButton:@"gearshape"
                               fallback:@"Settings"
                                 action:@selector(actionShowSettings:)
                                    tip:@"Plugin settings"];

    _btnPresets = [self makeIconButton:@"list.star"
                              fallback:@"Sets"
                                action:@selector(actionShowPresets:)
                                   tip:@"Highlight presets (load / save)"];

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.hasVerticalScroller = YES;
    scroll.hasHorizontalScroller = NO;
    scroll.autohidesScrollers = YES;
    scroll.scrollerStyle = NSScrollerStyleOverlay;

    _tableView = [[CustomHighlightTableView alloc] initWithFrame:NSZeroRect];
    ((CustomHighlightTableView *)_tableView).deleteDelegate = self;
    _tableView.dataSource = self;
    _tableView.delegate = self;
    _tableView.usesAlternatingRowBackgroundColors = YES;
    _tableView.allowsMultipleSelection = NO;
    _tableView.rowHeight = 18;
    _tableView.headerView = nil;

    NSTableColumn *colCk = [[NSTableColumn alloc] initWithIdentifier:@"enabled"];
    colCk.title = @"";
    colCk.width = 18;
    colCk.minWidth = 18;
    colCk.maxWidth = 18;
    [_tableView addTableColumn:colCk];

    NSTableColumn *colPt = [[NSTableColumn alloc] initWithIdentifier:@"pattern"];
    colPt.title = @"Keyword";
    colPt.resizingMask = NSTableColumnAutoresizingMask;
    [_tableView addTableColumn:colPt];
    scroll.documentView = _tableView;

    _btnAdd = [self makeIconButton:@"plus"
                          fallback:@"Add"
                            action:@selector(actionAdd:)
                               tip:@"Add selected text"];
    _btnDelete = [self makeIconButton:@"trash"
                             fallback:@"Del"
                               action:@selector(actionDelete:)
                                  tip:@"Delete selected keyword"];
    _btnNew = [self makeIconButton:@"doc.badge.plus"
                          fallback:@"New"
                            action:@selector(actionNew:)
                               tip:@"Clear all keywords"];
    _btnSelAll = [self makeIconButton:@"checkmark.circle"
                             fallback:@"All"
                               action:@selector(actionSelectAll:)
                                  tip:@"Enable all keywords"];
    _btnUnselAll = [self makeIconButton:@"xmark.circle"
                               fallback:@"None"
                                 action:@selector(actionUnselectAll:)
                                    tip:@"Disable all keywords"];
    _btnRefresh = [self makeIconButton:@"arrow.clockwise"
                              fallback:@"R"
                                action:@selector(actionRefresh:)
                                   tip:@"Re-apply highlights"];
    _btnPrev = [self makeIconButton:@"arrow.up"
                           fallback:@"Prev"
                             action:@selector(actionPrev:)
                                tip:@"Previous match"];
    _btnNext = [self makeIconButton:@"arrow.down"
                           fallback:@"Next"
                             action:@selector(actionNext:)
                                tip:@"Next match"];
    _btnOpen = [self makeIconButton:@"folder"
                           fallback:@"Open"
                             action:@selector(actionOpen:)
                                tip:@"Open keyword list"];
    _btnSave = [self makeIconButton:@"square.and.arrow.down"
                           fallback:@"Save"
                             action:@selector(actionSave:)
                                tip:@"Save keyword list"];
    _btnDebugParse = [self makeIconButton:@"waveform.path.ecg"
                                 fallback:@"DTMF"
                                   action:@selector(actionDebugParse:)
                                                                            tip:@"Analyze DTMF/Cert in selection"];
        _btnSamlFormat = [self makeIconButton:@"doc.text"
                                                                 fallback:@"SAML"
                                                                     action:@selector(actionSamlFormat:)
                                                                            tip:@"Pretty print selected SAML/XML block"];
    _btnDebugClear = [self makeIconButton:@"eraser"
                                 fallback:@"Clr"
                                   action:@selector(actionDebugClear:)
                                      tip:@"Clear debug log"];
        _btnDebugWrap = [NSButton buttonWithTitle:@"Wrap Off"
                                                                             target:self
                                                                             action:@selector(actionDebugWrap:)];
        _btnDebugWrap.bezelStyle = NSBezelStyleTexturedRounded;
        _btnDebugWrap.font = [NSFont systemFontOfSize:10 weight:NSFontWeightSemibold];
        _btnDebugWrap.toolTip = @"Toggle line wrapping in debug output";
        _btnDebugWrap.translatesAutoresizingMaskIntoConstraints = NO;
        [_btnDebugWrap.widthAnchor constraintGreaterThanOrEqualToConstant:70].active = YES;
        [_btnDebugWrap.heightAnchor constraintEqualToConstant:26].active = YES;
        _btnExtractNested = [self makeIconButton:@"archivebox"
                                                                        fallback:@"Xtr"
                                                                            action:@selector(actionExtractNested:)
                                                                                 tip:@"Browse archive and extract nested files"];

    NSStackView *topRow = [NSStackView stackViewWithViews:@[
        _colorDropdown,
        _btnAdd,
        _btnDelete,
        _btnNew,
        _btnSelAll,
        _btnUnselAll,
        _btnRefresh,
        _btnPresets,
        _btnSettings
    ]];
    topRow.spacing = 4;
    topRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    topRow.distribution = NSStackViewDistributionFillProportionally;
    topRow.translatesAutoresizingMaskIntoConstraints = NO;

    NSStackView *bottomRow = [NSStackView stackViewWithViews:@[
        _btnPrev,
        _btnNext,
        _btnOpen,
        _btnSave,
        _btnExtractNested,
        _btnDebugParse,
        _btnSamlFormat,
        _btnDebugClear
    ]];
    bottomRow.spacing = 4;
    bottomRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    bottomRow.distribution = NSStackViewDistributionFillEqually;
    bottomRow.translatesAutoresizingMaskIntoConstraints = NO;

    NSScrollView *debugScroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    debugScroll.translatesAutoresizingMaskIntoConstraints = NO;
    debugScroll.hasVerticalScroller = YES;
    debugScroll.hasHorizontalScroller = YES;
    debugScroll.autohidesScrollers = YES;
    debugScroll.scrollerStyle = NSScrollerStyleOverlay;
    debugScroll.drawsBackground = YES;
    debugScroll.backgroundColor = [NSColor textBackgroundColor];

    _debugTextView = [[NSTextView alloc] initWithFrame:NSZeroRect];
    _debugTextView.editable = NO;
    _debugTextView.selectable = YES;
    _debugTextView.richText = YES;
    _debugTextView.font = ccMonoFont(12, NSFontWeightRegular);
    _debugTextView.textContainerInset = NSMakeSize(8, 8);
    _debugTextView.automaticQuoteSubstitutionEnabled = NO;
    _debugTextView.automaticDashSubstitutionEnabled = NO;
    _debugTextView.automaticTextReplacementEnabled = NO;
    _debugTextView.backgroundColor = [NSColor textBackgroundColor];
    _debugTextView.horizontallyResizable = YES;
    _debugTextView.verticallyResizable = YES;
    if (_debugTextView.textContainer) {
        _debugTextView.textContainer.widthTracksTextView = NO;
        _debugTextView.textContainer.containerSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
        _debugTextView.textContainer.lineFragmentPadding = 0.0;
    }
    self.debugWrapEnabled = NO;
    [self updateDebugWrapUI];

    _debugTextView.string = gShowDiagnostics ? @"[debug] SmartHighlight debug panel ready\n" : @"";
    debugScroll.documentView = _debugTextView;

    NSView *tableContainer = [[NSView alloc] initWithFrame:NSZeroRect];
    tableContainer.translatesAutoresizingMaskIntoConstraints = NO;
    [tableContainer addSubview:scroll];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.leadingAnchor constraintEqualToAnchor:tableContainer.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:tableContainer.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:tableContainer.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:tableContainer.bottomAnchor],
    ]];

    NSView *debugContainer = [[NSView alloc] initWithFrame:NSZeroRect];
    debugContainer.translatesAutoresizingMaskIntoConstraints = NO;
    [debugContainer addSubview:debugScroll];
    [NSLayoutConstraint activateConstraints:@[
        [debugScroll.leadingAnchor constraintEqualToAnchor:debugContainer.leadingAnchor],
        [debugScroll.trailingAnchor constraintEqualToAnchor:debugContainer.trailingAnchor],
        [debugScroll.topAnchor constraintEqualToAnchor:debugContainer.topAnchor],
        [debugScroll.bottomAnchor constraintEqualToAnchor:debugContainer.bottomAnchor],
    ]];

    NSSplitView *split = [[NSSplitView alloc] initWithFrame:NSZeroRect];
    split.translatesAutoresizingMaskIntoConstraints = NO;
    split.vertical = NO;
    split.dividerStyle = NSSplitViewDividerStyleThin;
    [split addArrangedSubview:tableContainer];
    [split addArrangedSubview:debugContainer];

    [cv addSubview:topRow];
    _scopeLabel = [NSTextField labelWithString:ccScopeLabelText()];
    _scopeLabel.font = [NSFont systemFontOfSize:11];
    _scopeLabel.textColor = [NSColor secondaryLabelColor];
    _scopeLabel.lineBreakMode = NSLineBreakByTruncatingHead;
    _scopeLabel.toolTip = @"Folder whose keyword list is active (Settings > Highlight scope)";
    _scopeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [cv addSubview:_scopeLabel];
    [cv addSubview:split];
    [cv addSubview:bottomRow];

    [NSLayoutConstraint activateConstraints:@[
        [topRow.leadingAnchor constraintEqualToAnchor:cv.leadingAnchor constant:6],
        [topRow.trailingAnchor constraintEqualToAnchor:cv.trailingAnchor constant:-6],
        [topRow.topAnchor constraintEqualToAnchor:cv.topAnchor constant:6],
        [topRow.heightAnchor constraintEqualToConstant:30],

        [_scopeLabel.leadingAnchor constraintEqualToAnchor:cv.leadingAnchor constant:8],
        [_scopeLabel.trailingAnchor constraintEqualToAnchor:cv.trailingAnchor constant:-8],
        [_scopeLabel.topAnchor constraintEqualToAnchor:topRow.bottomAnchor constant:4],

        [split.leadingAnchor constraintEqualToAnchor:cv.leadingAnchor constant:6],
        [split.trailingAnchor constraintEqualToAnchor:cv.trailingAnchor constant:-6],
        [split.topAnchor constraintEqualToAnchor:_scopeLabel.bottomAnchor constant:4],

        [bottomRow.leadingAnchor constraintEqualToAnchor:cv.leadingAnchor constant:6],
        [bottomRow.trailingAnchor constraintEqualToAnchor:cv.trailingAnchor constant:-6],
        [bottomRow.topAnchor constraintEqualToAnchor:split.bottomAnchor constant:6],
        [bottomRow.bottomAnchor constraintEqualToAnchor:cv.bottomAnchor constant:-6],
        [bottomRow.heightAnchor constraintEqualToConstant:30],
    ]];

    [cv layoutSubtreeIfNeeded];
    [split setPosition:240 ofDividerAtIndex:0];
}

- (NSButton *)makeIconButton:(NSString *)symbol
                    fallback:(NSString *)fallback
                      action:(SEL)sel
                         tip:(NSString *)tip {
    NSButton *b = [NSButton buttonWithTitle:@"" target:self action:sel];
    NSImage *img = nil;
    if (@available(macOS 11.0, *)) {
        img = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:tip];
    }

    if (img) {
        b.image = img;
        b.imagePosition = NSImageOnly;
    } else {
        b.title = fallback;
        b.font = [NSFont systemFontOfSize:10 weight:NSFontWeightSemibold];
    }

    b.bezelStyle = NSBezelStyleTexturedRounded;
    b.toolTip = tip;
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [b.widthAnchor constraintGreaterThanOrEqualToConstant:28].active = YES;
    [b.heightAnchor constraintEqualToConstant:26].active = YES;
    return b;
}

- (void)show {
    [_panel makeKeyAndOrderFront:nil];
    [_panel orderFrontRegardless];
    [self reloadTable];
}

- (NSView *)panelViewForDocking {
    return _dockView;
}

- (void)reloadTable { [_tableView reloadData]; }

- (int)selectedStyleIndex {
    return (int)_colorDropdown.indexOfSelectedItem;
}

- (void)windowWillClose:(NSNotification *)notification {
    if (notification.object == _panel) {
        [_panel orderOut:nil];
    }
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tv {
    (void)tv;
    return (NSInteger)gHighlights.size();
}

- (NSView *)tableView:(NSTableView *)tv
   viewForTableColumn:(NSTableColumn *)col
                  row:(NSInteger)row {
    if (row < 0 || row >= (NSInteger)gHighlights.size()) return nil;
    const HighlightEntry &e = gHighlights[(size_t)row];

    if ([col.identifier isEqualToString:@"enabled"]) {
        NSButton *cb = [tv makeViewWithIdentifier:@"CkCell" owner:self];
        if (!cb) {
            cb = [[NSButton alloc] init];
            cb.buttonType = NSButtonTypeSwitch;
            cb.title = @"";
            cb.identifier = @"CkCell";
        }
        cb.state = e.enabled ? NSControlStateValueOn : NSControlStateValueOff;
        cb.tag = row;
        cb.target = self;
        cb.action = @selector(toggleEnabled:);
        return cb;
    }

    NSTextField *tf = [tv makeViewWithIdentifier:@"PtCell" owner:self];
    if (!tf) {
        tf = [[NSTextField alloc] init];
        tf.editable = NO;
        tf.bordered = NO;
        tf.drawsBackground = NO;
        tf.identifier = @"PtCell";
    }
    tf.stringValue = [NSString stringWithUTF8String:e.pattern.c_str()];
    return tf;
}

- (void)toggleEnabled:(NSButton *)sender {
    NSInteger row = sender.tag;
    if (row < 0 || row >= (NSInteger)gHighlights.size()) return;
    gHighlights[(size_t)row].enabled = (sender.state == NSControlStateValueOn);
    saveHighlights();
    applyAllHighlights();
}

// Button actions

- (void)actionAdd:(id)sender {
    (void)sender;
    [self addHighlightWithStyle:[self selectedStyleIndex] rotate:YES];
}

- (void)quickHighlight:(NSMenuItem *)item {
    [self addHighlightWithStyle:(int)item.tag rotate:NO];
}

- (void)addHighlightWithStyle:(int)styleIdx rotate:(BOOL)rotate {
    NppHandle h = curScintilla();
    if (!h) return;
    intptr_t selS = sci(h, SCI_GETSELECTIONSTART);
    intptr_t selE = sci(h, SCI_GETSELECTIONEND);
    std::string doc = getDocumentText(h);
    if (doc.empty()) return;

    std::string literal;
    if (selS == selE) {
        intptr_t ws = sci(h, SCI_WORDSTARTPOSITION, selS, 1);
        intptr_t we = sci(h, SCI_WORDENDPOSITION,   selS, 1);
        if (ws >= we || ws < 0 || we > (intptr_t)doc.size()) return;
        literal = doc.substr((size_t)ws, (size_t)(we - ws));
    } else {
        if (selS < 0 || selE > (intptr_t)doc.size() || selE <= selS) return;
        literal = doc.substr((size_t)selS, (size_t)(selE - selS));
    }
    if (literal.empty()) return;

    // Escape regex special chars so we match the literal string
    std::string pattern = std::regex_replace(
        literal,
        std::regex(R"([-\[\]{}()*+?.,\\^$|#\s])"),
        R"(\$&)");

    // Re-enable existing entry with same pattern+style
    for (auto &e : gHighlights) {
        if (e.pattern == pattern && e.styleIndex == styleIdx) {
            bool wasEnabled = e.enabled;
            e.enabled = true;
            saveHighlights();
            if (!wasEnabled)
                applySingleHighlight(indicatorForStyle(styleIdx), pattern);
            [self reloadTable];
            return;
        }
    }

    HighlightEntry e;
    e.pattern    = pattern;
    e.styleIndex = styleIdx;
    e.enabled    = true;
    e.ts         = (double)std::time(nullptr);
    gHighlights.push_back(e);

    saveHighlights();
    applySingleHighlight(indicatorForStyle(styleIdx), pattern);

    // Auto-rotate: advance dropdown to next style after each successful Add.
    if (rotate && gAutoRotateColor) {
        int next = (styleIdx + 1) % MAX_STYLES;
        [_colorDropdown selectItemAtIndex:next];
    }

    [self reloadTable];
    NSInteger newRow = (NSInteger)gHighlights.size() - 1;
    [_tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)newRow]
               byExtendingSelection:NO];
    [_tableView scrollRowToVisible:newRow];
}

- (void)actionDelete:(id)sender {
    NSInteger row = _tableView.selectedRow;
    if (row < 0 || row >= (NSInteger)gHighlights.size()) return;
    gHighlights.erase(gHighlights.begin() + row);
    saveHighlights();
    applyAllHighlights();
    [self reloadTable];
}

- (void)actionNew:(id)sender {
    gHighlights.clear();
    saveHighlights();
    NppHandle h = curScintilla();
    if (h) clearAllIndicators(h);
    gIndicatorStarts.clear();
    [self reloadTable];
}

- (void)actionSelectAll:(id)sender {
    for (auto &e : gHighlights) e.enabled = true;
    saveHighlights();
    applyAllHighlights();
    [self reloadTable];
}

- (void)actionUnselectAll:(id)sender {
    for (auto &e : gHighlights) e.enabled = false;
    saveHighlights();
    NppHandle h = curScintilla();
    if (h) clearAllIndicators(h);
    gIndicatorStarts.clear();
    [self reloadTable];
}

- (void)actionRefresh:(id)sender {
    applyAllHighlights();
}

- (void)appendDebugLine:(NSString *)line {
    if (!line) return;
    if (!gShowDiagnostics && ccIsDiagnosticLine(line)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!_debugTextView) return;

        NSFont *monoFont = ccMonoFont(12, NSFontWeightRegular);
        NSMutableParagraphStyle *para = [[NSMutableParagraphStyle alloc] init];
        para.lineSpacing = 2.0;

        NSMutableDictionary *baseAttrs = [@{
            NSForegroundColorAttributeName: [NSColor labelColor],
            NSFontAttributeName: monoFont,
            NSParagraphStyleAttributeName: para
        } mutableCopy];

        NSString *finalLine = [line stringByAppendingString:@"\n"];
        NSMutableAttributedString *entry = [[NSMutableAttributedString alloc] initWithString:finalLine
                                                                                   attributes:baseAttrs];

        NSRange closeBracket = [line rangeOfString:@"]"];
        if ([line hasPrefix:@"["] && closeBracket.location != NSNotFound) {
            NSRange tagRange = NSMakeRange(0, closeBracket.location + 1);
            NSString *tag = [[line substringWithRange:tagRange] lowercaseString];
            NSColor *tagColor = ccDynamicColor(ccRGBColor(69, 97, 140), ccRGBColor(140, 170, 215));

            if ([tag containsString:@"[cert]"]) {
                tagColor = ccDynamicColor(ccRGBColor(38, 115, 71), ccRGBColor(110, 205, 150));
            } else if ([tag containsString:@"[dtmf]"]) {
                tagColor = ccDynamicColor(ccRGBColor(33, 84, 173), ccRGBColor(120, 170, 255));
            } else if ([tag containsString:@"[extract]"]) {
                tagColor = ccDynamicColor(ccRGBColor(140, 89, 23), ccRGBColor(235, 180, 100));
            } else if ([tag containsString:@"[sip]"]) {
                tagColor = ccDynamicColor(ccRGBColor(148, 41, 112), ccRGBColor(225, 140, 200));
            } else if ([tag containsString:@"[debug]"]) {
                tagColor = [NSColor secondaryLabelColor];
            }

            [entry addAttribute:NSForegroundColorAttributeName value:tagColor range:tagRange];
            [entry addAttribute:NSFontAttributeName
                          value:ccMonoFont(12, NSFontWeightSemibold)
                          range:tagRange];
        }

        NSTextStorage *ts = _debugTextView.textStorage;
        if (!ts) return;
        [ts appendAttributedString:entry];
        [_debugTextView scrollRangeToVisible:NSMakeRange(ts.length, 0)];
    });
}

- (void)updateDebugWrapUI {
    if (!_debugTextView) return;

    self.btnDebugWrap.title = self.debugWrapEnabled ? @"Wrap On" : @"Wrap Off";

    _debugTextView.horizontallyResizable = !self.debugWrapEnabled;
    if (_debugTextView.textContainer) {
        _debugTextView.textContainer.widthTracksTextView = self.debugWrapEnabled;
        _debugTextView.textContainer.containerSize = self.debugWrapEnabled
            ? NSMakeSize(_debugTextView.bounds.size.width, CGFLOAT_MAX)
            : NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
    }

    NSScrollView *sv = _debugTextView.enclosingScrollView;
    if (sv) {
        sv.hasHorizontalScroller = !self.debugWrapEnabled;
    }
}

- (void)actionDebugWrap:(id)sender {
    (void)sender;
    self.debugWrapEnabled = !self.debugWrapEnabled;
    [self updateDebugWrapUI];
}

- (void)actionToggleAutoColor:(id)sender {
    (void)sender;
    // Called from the settings popover checkbox (tag 100)
    NSButton *btn = (NSButton *)sender;
    if ([btn isKindOfClass:[NSButton class]]) {
        gAutoRotateColor = (btn.state == NSControlStateValueOn);
        saveSettings();
    }
}

- (void)actionToggleCallTips:(id)sender {
    if ([sender isKindOfClass:[NSButton class]]) {
        gCallTipsEnabled = (((NSButton *)sender).state == NSControlStateValueOn);
        saveSettings();
    }
}

- (void)actionToggleAutoLang:(id)sender {
    if ([sender isKindOfClass:[NSButton class]]) {
        gAutoLanguageHint = (((NSButton *)sender).state == NSControlStateValueOn);
        saveSettings();
    }
}

- (void)refreshScopeUI {
    _scopeLabel.stringValue = ccScopeLabelText();
    [self reloadTable];
}

- (void)actionTogglePerFolder:(id)sender {
    if (![sender isKindOfClass:[NSButton class]]) return;
    bool on = (((NSButton *)sender).state == NSControlStateValueOn);
    if (on == gPerFolderScope) return;
    if (!on) saveHighlights();            // persist the active folder before leaving
    gPerFolderScope = on;
    gActiveScope.clear();
    saveSettings();
    if (on) {
        ccActivateScopeForCurrentBuffer();
    } else {
        gHighlights.clear();
        loadHighlights();
    }
    [self refreshScopeUI];
    applyAllHighlights();
}

- (void)actionToggleDiagnostics:(id)sender {
    if ([sender isKindOfClass:[NSButton class]]) {
        gShowDiagnostics = (((NSButton *)sender).state == NSControlStateValueOn);
        saveSettings();
    }
}

- (void)actionToggleSolid:(id)sender {
    if (![sender isKindOfClass:[NSButton class]]) return;
    gSolidHighlight = (((NSButton *)sender).state == NSControlStateValueOn);
    saveSettings();
    if (gSolidHighlight && !solidActive())
        [self appendDebugLine:@"[highlight] Solid style is not available on this host (it did not provide free indicators); using the subtle style."];
    setupIndicators(g_nppData._scintillaMainHandle);
    setupIndicators(g_nppData._scintillaSecondHandle);
    applyAllHighlights();
}

- (void)actionExtractSourceChanged:(NSPopUpButton *)sender {
    NSInteger i = sender.indexOfSelectedItem;
    gExtractSourceAction = (i >= 0 && i <= 2) ? (int)i : 0;
    saveSettings();
}

- (void)actionUseParentScope:(id)sender {
    (void)sender;
    if (!ccPromoteScopeToParent()) {
        [self appendDebugLine:@"[debug] No parent scope available (per-folder mode needed, and not at home/root)."];
        return;
    }
    [self refreshScopeUI];
    applyAllHighlights();
    [self appendDebugLine:[NSString stringWithFormat:@"[debug] Merged into parent scope: %@", ccScopeLabelText()]];
}

- (void)actionDebugWrapToggle:(id)sender {
    (void)sender;
    self.debugWrapEnabled = !self.debugWrapEnabled;
    [self updateDebugWrapUI];
}

- (void)actionShowSettings:(id)sender {
    (void)sender;

    // Rebuild popover every time so color wells reflect current palette
    _settingsPopover = [[NSPopover alloc] init];
    _settingsPopover.behavior = NSPopoverBehaviorTransient;

    // ── Title ──────────────────────────────────────────────────────────
    NSTextField *titleLabel = [NSTextField labelWithString:@"SmartHighlight Settings"];
    titleLabel.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];

    // ── Checkboxes ─────────────────────────────────────────────────────
    NSButton *chkAutoColor = [NSButton checkboxWithTitle:@"Auto color — advance color on each Add"
                                                  target:self
                                                  action:@selector(actionToggleAutoColor:)];
    chkAutoColor.font  = [NSFont systemFontOfSize:12];
    chkAutoColor.tag   = 100;
    chkAutoColor.state = gAutoRotateColor ? NSControlStateValueOn : NSControlStateValueOff;

    NSButton *chkSolid = [NSButton checkboxWithTitle:@"Solid highlight (inverted text)"
                                              target:self
                                              action:@selector(actionToggleSolid:)];
    chkSolid.font  = [NSFont systemFontOfSize:12];
    chkSolid.state = gSolidHighlight ? NSControlStateValueOn : NSControlStateValueOff;
    chkSolid.toolTip = @"Opaque background with white or dark text, chosen for contrast. Off: translucent box over the text.";

    NSButton *chkWrap = [NSButton checkboxWithTitle:@"Wrap lines in debug panel"
                                             target:self
                                             action:@selector(actionDebugWrapToggle:)];
    chkWrap.font  = [NSFont systemFontOfSize:12];
    chkWrap.tag   = 101;
    chkWrap.state = self.debugWrapEnabled ? NSControlStateValueOn : NSControlStateValueOff;

    // ── Separator 1 ────────────────────────────────────────────────────
    NSButton *chkTips = [NSButton checkboxWithTitle:@"Hover tips (Q.850 / DTMF meaning)"
                                             target:self
                                             action:@selector(actionToggleCallTips:)];
    chkTips.font  = [NSFont systemFontOfSize:12];
    chkTips.state = gCallTipsEnabled ? NSControlStateValueOn : NSControlStateValueOff;

    NSButton *chkLang = [NSButton checkboxWithTitle:@"Suggest CiscoCollab language on Cisco logs"
                                             target:self
                                             action:@selector(actionToggleAutoLang:)];
    chkLang.font  = [NSFont systemFontOfSize:12];
    chkLang.state = gAutoLanguageHint ? NSControlStateValueOn : NSControlStateValueOff;

    NSButton *chkScope = [NSButton checkboxWithTitle:@"Highlight scope: per folder (off = global)"
                                              target:self
                                              action:@selector(actionTogglePerFolder:)];
    chkScope.font  = [NSFont systemFontOfSize:12];
    chkScope.state = gPerFolderScope ? NSControlStateValueOn : NSControlStateValueOff;

    NSButton *btnParent = [NSButton buttonWithTitle:@"Use parent folder's list"
                                             target:self
                                             action:@selector(actionUseParentScope:)];
    btnParent.font = [NSFont systemFontOfSize:11];
    btnParent.bezelStyle = NSBezelStyleRounded;
    btnParent.toolTip = @"Merge this folder's keywords into its parent folder and use that list from now on";

    NSButton *chkDiag = [NSButton checkboxWithTitle:@"Show diagnostic messages in the log"
                                             target:self
                                             action:@selector(actionToggleDiagnostics:)];
    chkDiag.font  = [NSFont systemFontOfSize:12];
    chkDiag.state = gShowDiagnostics ? NSControlStateValueOn : NSControlStateValueOff;
    chkDiag.toolTip = @"Off: the log shows only extraction progress and parser results.";

    NSTextField *extractLbl = [NSTextField labelWithString:@"After extracting, the original archive:"];
    extractLbl.font = [NSFont systemFontOfSize:12];
    NSPopUpButton *extractPop = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [extractPop addItemsWithTitles:@[@"Is moved to the Trash", @"Is deleted permanently", @"Is kept"]];
    [extractPop selectItemAtIndex:gExtractSourceAction];
    extractPop.font = [NSFont systemFontOfSize:12];
    extractPop.target = self;
    extractPop.action = @selector(actionExtractSourceChanged:);
    extractPop.toolTip = @"Nested archives inside the extracted folder are always removed; only the file you selected follows this setting.";

    NSBox *sep1 = [[NSBox alloc] init];
    sep1.boxType = NSBoxSeparator;

    // ── Color palette ──────────────────────────────────────────────────
    NSTextField *paletteLabel = [NSTextField labelWithString:@"Highlight Colors  (click to edit)"];
    paletteLabel.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];

    // Build two rows of 5 color wells each
    NSMutableArray *row1Wells = [NSMutableArray array];
    NSMutableArray *row2Wells = [NSMutableArray array];

    for (int i = 0; i < MAX_STYLES; i++) {
        NSColorWell *well = [[NSColorWell alloc] initWithFrame:NSMakeRect(0, 0, 34, 34)];
        well.color = styleNSColor(i);
        well.tag   = 200 + i;
        well.target = self;
        well.action = @selector(actionColorWellChanged:);
        well.toolTip = [NSString stringWithUTF8String:kStyleNames[i]];

        // Label below color well
        NSTextField *nameLbl = [NSTextField labelWithString:[NSString stringWithUTF8String:kStyleNames[i]]];
        nameLbl.font      = [NSFont systemFontOfSize:9];
        nameLbl.alignment = NSTextAlignmentCenter;

        NSStackView *cell = [NSStackView stackViewWithViews:@[well, nameLbl]];
        cell.orientation = NSUserInterfaceLayoutOrientationVertical;
        cell.spacing     = 2;
        cell.alignment   = NSLayoutAttributeCenterX;

        if (i < 5) [row1Wells addObject:cell];
        else       [row2Wells addObject:cell];
    }

    NSStackView *wellRow1 = [NSStackView stackViewWithViews:row1Wells];
    wellRow1.spacing     = 6;
    wellRow1.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    wellRow1.distribution = NSStackViewDistributionFillEqually;

    NSStackView *wellRow2 = [NSStackView stackViewWithViews:row2Wells];
    wellRow2.spacing     = 6;
    wellRow2.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    wellRow2.distribution = NSStackViewDistributionFillEqually;

    // ── Reset button ───────────────────────────────────────────────────
    NSBox *sep2 = [[NSBox alloc] init];
    sep2.boxType = NSBoxSeparator;

    NSButton *btnReset = [NSButton buttonWithTitle:@"Reset to Defaults"
                                            target:self
                                            action:@selector(actionResetPalette:)];
    btnReset.font = [NSFont systemFontOfSize:11];
    btnReset.bezelStyle = NSBezelStyleRounded;

    NSStackView *resetRow = [NSStackView stackViewWithViews:@[btnReset]];
    resetRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    resetRow.distribution = NSStackViewDistributionGravityAreas;

    // ── Main stack ─────────────────────────────────────────────────────
    NSBox *sep0 = [[NSBox alloc] init];
    sep0.boxType = NSBoxSeparator;

    NSStackView *stack = [NSStackView stackViewWithViews:@[
        titleLabel, sep0,
        chkAutoColor, chkSolid, chkWrap, chkTips, chkLang, chkScope, btnParent, chkDiag, extractLbl, extractPop,
        sep1,
        paletteLabel, wellRow1, wellRow2,
        sep2, resetRow
    ]];
    stack.orientation  = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment    = NSLayoutAttributeLeading;
    stack.spacing      = 8;
    stack.edgeInsets   = NSEdgeInsetsMake(14, 16, 14, 16);
    stack.translatesAutoresizingMaskIntoConstraints = NO;

    NSView *contentView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 380, 520)];
    [contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor      constraintEqualToAnchor:contentView.topAnchor],
        [stack.leadingAnchor  constraintEqualToAnchor:contentView.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:contentView.trailingAnchor],
        [stack.bottomAnchor   constraintEqualToAnchor:contentView.bottomAnchor],
    ]];

    NSViewController *vc = [[NSViewController alloc] init];
    vc.view = contentView;
    _settingsPopover.contentViewController = vc;

    [_settingsPopover showRelativeToRect:_btnSettings.bounds
                                  ofView:_btnSettings
                           preferredEdge:NSRectEdgeMaxY];
}

- (void)actionColorWellChanged:(NSColorWell *)sender {
    int idx = (int)(sender.tag - 200);
    if (idx < 0 || idx >= MAX_STYLES) return;
    NSColor *c = [sender.color colorUsingColorSpace:[NSColorSpace deviceRGBColorSpace]];
    if (!c) return;
    int r = (int)(c.redComponent   * 255);
    int g = (int)(c.greenComponent * 255);
    int b = (int)(c.blueComponent  * 255);
    kStyleColor[idx] = rgb(r, g, b);
    savePalette();
    // Update indicators and dropdown swatch on both views
    setupIndicators(g_nppData._scintillaMainHandle);
    setupIndicators(g_nppData._scintillaSecondHandle);
    applyAllHighlights();
    // Refresh the color dot in the dropdown
    dispatch_async(dispatch_get_main_queue(), ^{
        [self refreshDropdownColors];
    });
}

- (void)actionResetPalette:(id)sender {
    (void)sender;
    for (int i = 0; i < MAX_STYLES; i++)
        kStyleColor[i] = kDefaultStyleColor[i];
    savePalette();
    setupIndicators(g_nppData._scintillaMainHandle);
    setupIndicators(g_nppData._scintillaSecondHandle);
    applyAllHighlights();
    [self refreshDropdownColors];
    // Reopen to reflect new colors
    [_settingsPopover close];
    [self actionShowSettings:sender];
}

- (void)refreshDropdownColors {
    for (int i = 0; i < MAX_STYLES; i++) {
        NSMenuItem *item = [_colorDropdown itemAtIndex:i];
        if (!item) continue;
        NSMutableAttributedString *attrStr = [[NSMutableAttributedString alloc] initWithString:@"● "];
        [attrStr addAttribute:NSForegroundColorAttributeName
                        value:styleNSColor(i)
                        range:NSMakeRange(0, 1)];
        NSString *name = [NSString stringWithUTF8String:kStyleNames[i]];
        NSAttributedString *nameStr = [[NSAttributedString alloc]
            initWithString:name
                attributes:@{NSForegroundColorAttributeName: [NSColor labelColor]}];
        [attrStr appendAttributedString:nameStr];
        [item setAttributedTitle:attrStr];
    }
}

- (void)actionSamlFormat:(id)sender {
    (void)sender;
    NppHandle h = curScintilla();
    if (!h) {
        [self appendDebugLine:@"[saml] No active editor handle."];
        return;
    }

    std::string doc = getDocumentText(h);
    if (doc.empty()) {
        [self appendDebugLine:@"[saml] Document is empty."];
        return;
    }

    intptr_t selS = sci(h, SCI_GETSELECTIONSTART);
    intptr_t selE = sci(h, SCI_GETSELECTIONEND);
    if (selE <= selS || selS < 0 || selE > (intptr_t)doc.size()) {
        [self appendDebugLine:@"[saml] Select XML/SAML block first."];
        return;
    }

    std::string selected = doc.substr((size_t)selS, (size_t)(selE - selS));
    NSString *selectedText = [[NSString alloc] initWithBytes:selected.data()
                                                      length:selected.size()
                                                    encoding:NSUTF8StringEncoding];
    if (!selectedText || selectedText.length == 0) {
        [self appendDebugLine:@"[saml] Selection is not valid UTF-8 text."];
        return;
    }

    NSRange firstLt = [selectedText rangeOfString:@"<"];
    NSRange lastGt = [selectedText rangeOfString:@">" options:NSBackwardsSearch];
    if (firstLt.location == NSNotFound || lastGt.location == NSNotFound || lastGt.location <= firstLt.location) {
        [self appendDebugLine:@"[saml] No XML fragment detected in selection."];
        return;
    }

    NSRange xmlRange = NSMakeRange(firstLt.location, (lastGt.location - firstLt.location + 1));
    NSString *xmlFragment = [selectedText substringWithRange:xmlRange];

    NSString *fmtErr = nil;
    NSString *prettyXml = ccPrettyPrintXmlFragment(xmlFragment, &fmtErr);
    if (!prettyXml || prettyXml.length == 0) {
        [self appendDebugLine:[NSString stringWithFormat:@"[saml] %@", fmtErr ?: @"Failed to format XML."]];
        return;
    }

    NSString *prefix = [selectedText substringToIndex:xmlRange.location];
    NSString *suffix = [selectedText substringFromIndex:(xmlRange.location + xmlRange.length)];
    NSString *trimPrefix = [prefix stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *trimSuffix = [suffix stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

    NSMutableString *replacement = [NSMutableString string];
    if (trimPrefix.length > 0) {
        [replacement appendString:prefix];
        if (![prefix hasSuffix:@"\n"]) [replacement appendString:@"\n"];
    }
    [replacement appendString:prettyXml];
    if (trimSuffix.length > 0) {
        if (![replacement hasSuffix:@"\n"]) [replacement appendString:@"\n"];
        [replacement appendString:suffix];
    }

    NSData *repData = [replacement dataUsingEncoding:NSUTF8StringEncoding];
    if (!repData) {
        [self appendDebugLine:@"[saml] Failed to encode formatted XML as UTF-8."];
        return;
    }

    sci(h, SCI_BEGINUNDOACTION);
    sci(h, SCI_SETTARGETSTART, (uintptr_t)selS, 0);
    sci(h, SCI_SETTARGETEND, (uintptr_t)selE, 0);
    sci(h, SCI_REPLACETARGET, repData.length, (intptr_t)repData.bytes);
    sci(h, SCI_ENDUNDOACTION);

    [self appendDebugLine:@"[saml] Pretty print applied to selected XML block."];
}

- (void)actionExtractNested:(id)sender {
    (void)sender;
    NSOpenPanel *op = [NSOpenPanel openPanel];
    op.title = @"Select Compressed File(s)";
    op.canChooseFiles = YES;
    op.canChooseDirectories = NO;
    op.allowsMultipleSelection = YES;
    op.allowedFileTypes = @[@"zip", @"tar", @"gz", @"tgz", @"7z", @"rar"];

    if ([op runModal] != NSModalResponseOK || op.URLs.count == 0) return;

    NSMutableArray<NSString *> *archivePaths = [NSMutableArray array];
    for (NSURL *u in op.URLs) {
        if (!u.path) continue;
        if (ccIsSupportedArchivePath(u.path)) {
            [archivePaths addObject:u.path];
        }
    }

    if (archivePaths.count == 0) {
        [self appendDebugLine:@"[extract] No supported archives selected."];
        return;
    }

    [self appendDebugLine:[NSString stringWithFormat:@"[extract] Starting extraction for %lu file(s)", (unsigned long)archivePaths.count]];

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];

        for (NSString *archivePath in archivePaths) {
            NSString *topOutput = ccUniqueNestedOutputDir(archivePath);
            NSString *err = nil;
            [self appendDebugLine:[NSString stringWithFormat:@"[extract] File: %@", [archivePath lastPathComponent]]];

            if (!ccExtractArchiveToDirectory(archivePath, topOutput, &err)) {
                [self appendDebugLine:[NSString stringWithFormat:@"[extract] Failed: %@", err ?: @"unknown"]];
                continue;
            }
            [self appendDebugLine:[NSString stringWithFormat:@"[extract] Output: %@", topOutput]];
            
            // Fix permissions on extracted directory
            NSString *permErr = nil;
            if (!ccFixDirectoryPermissions(topOutput, &permErr)) {
                [self appendDebugLine:[NSString stringWithFormat:@"[extract] Warning: could not fix permissions on %@", topOutput]];
            }

            // Depth-bounded worklist. The walk previously had no limit: an archive
            // containing itself recursed until the disk filled. 50 matches the
            // Python tool this was ported from.
            NSMutableArray<NSDictionary *> *pendingDirs =
                [NSMutableArray arrayWithObject:@{@"path": topOutput, @"depth": @(0)}];
            NSInteger nestedCount = 0;

            while (pendingDirs.count > 0) {
                NSDictionary *item = pendingDirs.firstObject;
                [pendingDirs removeObjectAtIndex:0];
                NSString *dir    = item[@"path"];
                NSInteger depth  = [item[@"depth"] integerValue];

                NSDirectoryEnumerator *en = [fm enumeratorAtURL:[NSURL fileURLWithPath:dir]
                                      includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                                                         options:NSDirectoryEnumerationSkipsHiddenFiles
                                                    errorHandler:nil];
                for (NSURL *url in en) {
                    NSNumber *isDir = nil;
                    [url getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil];
                    if (isDir.boolValue) continue;

                    NSString *p = url.path;
                    NSString *lower = [p lowercaseString];
                    
                    // Skip .gzo (open files)
                    if ([lower hasSuffix:@".gzo"]) continue;
                    
                    // Handle plain .gz files: extract to parent directory, don't recurse
                    if ([lower hasSuffix:@".gz"] && ![lower hasSuffix:@".tar.gz"] && ![lower hasSuffix:@".tgz"]) {
                        NSString *parentDir = [p stringByDeletingLastPathComponent];
                        NSString *gzErr = nil;
                        if (ccExtractGzipFile(p, parentDir, &gzErr)) {
                            // Intermediate copy already unpacked next to the user's data: remove it
                            // for good so the extraction stays tidy. Only the archive the user
                            // selected follows the Trash / delete / keep setting.
                            NSError *rmErr = nil;
                            if ([fm removeItemAtPath:p error:&rmErr]) {
                                [self appendDebugLine:[NSString stringWithFormat:@"[extract] Nested: %@ -> extracted", [p lastPathComponent]]];
                            } else {
                                [self appendDebugLine:[NSString stringWithFormat:@"[extract] Nested: %@ -> extracted (could not remove: %@)", [p lastPathComponent], rmErr.localizedDescription ?: @"unknown"]];
                            }
                        } else {
                            [self appendDebugLine:[NSString stringWithFormat:@"[extract] Nested failed (%@): %@", [p lastPathComponent], gzErr ?: @"unknown"]];
                        }
                        continue;
                    }
                    
                    // Only process archive containers (.zip, .tar, .tar.gz, .tgz, .7z, .rar)
                    if (!ccIsSupportedArchivePath(p)) continue;

                    NSString *nestedOut = ccUniqueNestedOutputDir(p);
                    NSString *nestedErr = nil;
                    if (ccExtractArchiveToDirectory(p, nestedOut, &nestedErr)) {
                        // Fix permissions on nested extracted directory
                        NSString *nestedPermErr = nil;
                        if (!ccFixDirectoryPermissions(nestedOut, &nestedPermErr)) {
                            [self appendDebugLine:[NSString stringWithFormat:@"[extract] Warning: could not fix permissions on nested %@", nestedOut]];
                        }
                        nestedCount++;
                        NSError *nestedRmErr = nil;
                        if (![fm removeItemAtPath:p error:&nestedRmErr]) {
                            [self appendDebugLine:[NSString stringWithFormat:@"[extract] Kept %@ (could not remove: %@)", [p lastPathComponent], nestedRmErr.localizedDescription ?: @"unknown"]];
                        }
                        if (depth + 1 < kCCMaxNestingDepth) {
                            [pendingDirs addObject:@{@"path": nestedOut, @"depth": @(depth + 1)}];
                        } else {
                            [self appendDebugLine:[NSString stringWithFormat:@"[extract] Depth limit (%ld) reached; not descending into %@",
                                                  (long)kCCMaxNestingDepth, [nestedOut lastPathComponent]]];
                        }
                        [self appendDebugLine:[NSString stringWithFormat:@"[extract] Nested: %@ -> %@", [p lastPathComponent], [nestedOut lastPathComponent]]];
                    } else {
                        [self appendDebugLine:[NSString stringWithFormat:@"[extract] Nested failed (%@): %@", [p lastPathComponent], nestedErr ?: @"unknown"]];
                    }
                }
            }

            NSString *srcName = [archivePath lastPathComponent];
            if (![fm fileExistsAtPath:archivePath]) {
                // already gone
            } else if (gExtractSourceAction == 2) {
                [self appendDebugLine:[NSString stringWithFormat:@"[extract] Source kept: %@", srcName]];
            } else if (gExtractSourceAction == 0) {
                NSString *trashErr = nil, *landed = nil;
                if (ccTrashItemAtPath(archivePath, &landed, &trashErr)) {
                    [self appendDebugLine:[NSString stringWithFormat:@"[extract] Source moved to Trash: %@%@", srcName,
                                          landed.length ? [NSString stringWithFormat:@" (recover from %@)", landed] : @""]];
                } else {
                    [self appendDebugLine:[NSString stringWithFormat:
                        @"[extract] Warning: could not move %@ to Trash, original kept (%@)",
                        srcName, trashErr ?: @"unknown"]];
                }
            } else {
                NSError *removeErr = nil;
                if ([fm removeItemAtPath:archivePath error:&removeErr]) {
                    [self appendDebugLine:[NSString stringWithFormat:@"[extract] Source deleted: %@", srcName]];
                } else {
                    [self appendDebugLine:[NSString stringWithFormat:@"[extract] Warning: could not remove source %@ (%@)",
                                          srcName, removeErr.localizedDescription ?: @"unknown"]];
                }
            }

            [self appendDebugLine:[NSString stringWithFormat:@"[extract] Completed: %@ (%ld nested extracted)", [topOutput lastPathComponent], (long)nestedCount]];
            dispatch_async(dispatch_get_main_queue(), ^{
                [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:topOutput]];
            });
        }
    });
}

- (void)appendParserSeparator:(NSString *)tag {
    [self appendDebugLine:[NSString stringWithFormat:@"[%@] ----------------------------------------", tag ?: @"parser"]];
}

- (void)appendParserSection:(NSString *)tag title:(NSString *)title {
    NSString *safeTag = tag ?: @"parser";
    NSString *safeTitle = title ?: @"section";
    [self appendDebugLine:[NSString stringWithFormat:@"[%@] %@", safeTag, safeTitle]];
}

- (void)appendParserField:(NSString *)tag key:(NSString *)key value:(NSString *)value {
    NSString *safeTag = tag ?: @"parser";
    NSString *safeKey = key ?: @"field";
    NSString *safeVal = value ?: @"-";
    NSMutableString *padKey = [safeKey mutableCopy];
    while (padKey.length < 18) {
        [padKey appendString:@" "];
    }
    [self appendDebugLine:[NSString stringWithFormat:@"[%@]   %@: %@", safeTag, padKey, safeVal]];
}

- (void)actionDebugParse:(id)sender {
    (void)sender;
    NppHandle h = curScintilla();
    if (!h) {
        [self appendDebugLine:@"[dtmf] No active editor handle."];
        return;
    }

    std::string doc = getDocumentText(h);
    if (doc.empty()) {
        [self appendDebugLine:@"[dtmf] Document is empty."];
        return;
    }

    intptr_t selS = sci(h, SCI_GETSELECTIONSTART);
    intptr_t selE = sci(h, SCI_GETSELECTIONEND);
    std::string context;

    if (selE > selS && selS >= 0 && selE <= (intptr_t)doc.size()) {
        context = doc.substr((size_t)selS, (size_t)(selE - selS));
    } else {
        intptr_t cur = sci(h, SCI_GETCURRENTPOS);
        if (cur < 0) cur = 0;
        if (cur > (intptr_t)doc.size()) cur = (intptr_t)doc.size();

        intptr_t lineStart = cur;
        while (lineStart > 0 && doc[(size_t)lineStart - 1] != '\n') lineStart--;

        intptr_t lineEnd = cur;
        while (lineEnd < (intptr_t)doc.size() && doc[(size_t)lineEnd] != '\n') lineEnd++;

        if (lineEnd > lineStart)
            context = doc.substr((size_t)lineStart, (size_t)(lineEnd - lineStart));
    }

    if (context.empty()) {
        [self appendDebugLine:@"[dtmf] No selection/current line to analyze."];
        return;
    }

    // Try certificate decode first (SAML/XML X509 blocks), then fallback to DTMF.
    NSString *ctxText = [[NSString alloc] initWithBytes:context.data()
                                                 length:context.size()
                                               encoding:NSUTF8StringEncoding];
    NSString *certErr = nil;
    NSString *certSummary = ccDecodeX509SummaryFromText(ctxText, &certErr);

    if (!certSummary) {
        // Fallback: search the full document in case current selection/line is partial.
        NSString *docText = [[NSString alloc] initWithBytes:doc.data()
                                                     length:doc.size()
                                                   encoding:NSUTF8StringEncoding];
        certSummary = ccDecodeX509SummaryFromText(docText, &certErr);
    }

    if (certSummary && certSummary.length > 0) {
        [self appendParserSeparator:@"cert"];
        [self appendParserSection:@"cert" title:@"X509 Certificate (SAML/XML)"];

        NSArray<NSString *> *lines = [certSummary componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
        NSInteger shown = 0;
        for (NSString *line in lines) {
            if (line.length == 0) continue;
            [self appendDebugLine:[NSString stringWithFormat:@"[cert]   %@", line]];
            shown++;
            if (shown >= 40) {
                [self appendDebugLine:@"[cert]   ...(output truncated)"];
                break;
            }
        }
        return;
    }

        std::string clipped = context.substr(0, std::min<size_t>(context.size(), 180));
        [self appendParserField:@"dtmf"
                                                key:@"context"
                                            value:[NSString stringWithUTF8String:clipped.c_str()]];

    bool foundAny = false;

    // SIP Reason parser: Reason: Q.850;cause=<n>;text=...
    try {
        std::regex q850Re(R"((Reason\s*:\s*Q\.850\s*;\s*cause\s*=\s*(\d+)(?:\s*;\s*text\s*=\s*\"?([^\"\r\n;]*)\"?)?))",
                          std::regex_constants::icase);
        auto sBegin = std::sregex_iterator(context.begin(), context.end(), q850Re);
        auto sEnd = std::sregex_iterator();
        for (auto it = sBegin; it != sEnd; ++it) {
            foundAny = true;
            std::smatch mm = *it;
            int cause = std::stoi(mm.str(2));
            NSString *meaning = ccQ850CauseMeaning(cause);

            [self appendParserSeparator:@"sip"];
            [self appendParserSection:@"sip" title:@"SIP Reason (Q.850)"];
            [self appendParserField:@"sip"
                                key:@"header"
                              value:[NSString stringWithUTF8String:mm.str(1).c_str()]];
            [self appendParserField:@"sip"
                                key:@"cause"
                              value:[NSString stringWithFormat:@"%d", cause]];
            [self appendParserField:@"sip"
                                key:@"meaning"
                              value:meaning ?: @"Unknown"];

            if (mm.size() >= 4 && !mm.str(3).empty()) {
                [self appendParserField:@"sip"
                                    key:@"text"
                                  value:[NSString stringWithUTF8String:mm.str(3).c_str()]];
            }
        }
    } catch (...) {
        [self appendDebugLine:@"[sip] Parser error while evaluating Q.850 reason header."];
    }

    auto dtmfConfigNameFromCode = [](int code) -> const char * {
        return ccDtmfConfigMeaning(code).UTF8String;
    };

    auto methodNameFromCode = [](int code) -> const char * {
        return ccDtmfMethodMeaning(code).UTF8String;
    };

    auto yesNo = [](int v) -> const char * {
        return v ? "Yes" : "No";
    };

    try {
        std::smatch m;
        std::regex tupleRe(
            R"((party[12]DTMF)\(\s*(\d+)\s+(\d+)\s+\(([^)]*)\)\s+(\d+)\s+(\d+)\s*\))",
            std::regex_constants::icase);

        auto begin = std::sregex_iterator(context.begin(), context.end(), tupleRe);
        auto end = std::sregex_iterator();
        for (auto it = begin; it != end; ++it) {
            foundAny = true;
            std::smatch mm = *it;

            std::string party = mm.str(1);
            int enabled = std::stoi(mm.str(2));
            int methodCode = std::stoi(mm.str(3));
            std::string payloadSpec = mm.str(4);
            int flag1 = std::stoi(mm.str(5));
            int flag2 = std::stoi(mm.str(6));

                        [self appendParserSeparator:@"dtmf"];
                        [self appendParserSection:@"dtmf"
                                                                title:[NSString stringWithUTF8String:party.c_str()]];
                        [self appendParserField:@"dtmf"
                                                                key:@"dtmf config"
                                                            value:[NSString stringWithFormat:@"%s (%d)",
                                                                         dtmfConfigNameFromCode(enabled), enabled]];
                        [self appendParserField:@"dtmf"
                                                                key:@"dtmf method"
                                                            value:[NSString stringWithFormat:@"%s (%d)",
                                                                         methodNameFromCode(methodCode), methodCode]];
                        [self appendParserField:@"dtmf"
                                                                key:@"wantDTMFreception"
                                                            value:[NSString stringWithUTF8String:yesNo(flag1)]];
                        [self appendParserField:@"dtmf"
                                                                key:@"provideOOB"
                                                            value:[NSString stringWithUTF8String:yesNo(flag2)]];

            std::regex pairRe(R"((\d+)\s*:\s*(\d+))");
            auto pBegin = std::sregex_iterator(payloadSpec.begin(), payloadSpec.end(), pairRe);
            auto pEnd = std::sregex_iterator();
            if (pBegin == pEnd) {
                [self appendParserField:@"dtmf"
                                    key:@"payload"
                                  value:[NSString stringWithFormat:@"(none parsed from: %@)", ccTrimPayloadSpec(payloadSpec)]];
            } else {
                int idx = 0;
                for (auto pit = pBegin; pit != pEnd; ++pit) {
                    idx++;
                    int payload = std::stoi((*pit).str(1));
                    int clockRate = std::stoi((*pit).str(2));
                    if (idx == 1) {
                        [self appendParserField:@"dtmf"
                                            key:@"payload"
                                          value:[NSString stringWithFormat:@"%d", payload]];
                        [self appendParserField:@"dtmf"
                                            key:@"clock"
                                          value:[NSString stringWithFormat:@"%d", clockRate]];
                    } else {
                        [self appendParserField:@"dtmf"
                                            key:[NSString stringWithFormat:@"altPayload[%d]", idx]
                                          value:[NSString stringWithFormat:@"%d:%d", payload, clockRate]];
                    }
                }
            }
        }

        // Fallback heuristics for unstructured lines.
        std::regex methodRe(R"((dtmf|kpml|rfc\s*2833|sip\s*info|out\s*of\s*band|in\s*band))",
                            std::regex_constants::icase);
        if (!foundAny && std::regex_search(context, m, methodRe)) {
            foundAny = true;
            [self appendDebugLine:[NSString stringWithFormat:@"[dtmf] method(text): %s", m.str(1).c_str()]];
        }

        std::regex payloadRe(R"((?:payload(?:type)?|pt)\s*[:=]\s*(\d+))",
                             std::regex_constants::icase);
        if (!foundAny && std::regex_search(context, m, payloadRe)) {
            foundAny = true;
            [self appendDebugLine:[NSString stringWithFormat:@"[dtmf] payload: %s", m.str(1).c_str()]];
        }
    } catch (...) {
        [self appendDebugLine:@"[dtmf] Parser error while evaluating regex."];
        return;
    }

    if (!foundAny)
        [self appendDebugLine:@"[dtmf] No DTMF markers found in selected context."];
}

- (BOOL)autoParseRelevantAtPosition:(intptr_t)pos inHandle:(NppHandle)h {
    if (!h || pos < 0) return NO;

    std::string doc = getDocumentText(h);
    if (doc.empty() || pos >= (intptr_t)doc.size()) return NO;

    intptr_t lineStart = pos;
    while (lineStart > 0 && doc[(size_t)lineStart - 1] != '\n') lineStart--;

    intptr_t lineEnd = pos;
    while (lineEnd < (intptr_t)doc.size() && doc[(size_t)lineEnd] != '\n') lineEnd++;

    if (lineEnd <= lineStart) return NO;
    std::string line = doc.substr((size_t)lineStart, (size_t)(lineEnd - lineStart));
    if (line.empty()) return NO;

    // Dedupe: skip if we already emitted for this exact line.
    if (gLastParsedHandle == (uintptr_t)h &&
        gLastParsedLineStart == lineStart &&
        gLastParsedLineText == line) {
        return NO;
    }

    bool hasQ850 = false;
    bool hasDtmf = false;
    bool hasCert = false;
    try {
        hasQ850 = std::regex_search(line, std::regex(R"(Reason\s*:\s*Q\.850\s*;\s*cause\s*=\s*\d+)", std::regex_constants::icase));
        hasDtmf = std::regex_search(line, std::regex(R"((party[12]DTMF\(|\bdtmf\b|\bkpml\b|rfc\s*2833|sip\s*info))", std::regex_constants::icase));
    } catch (...) {
        return NO;
    }
    hasCert = (line.find("X509Certificate") != std::string::npos ||
               line.find("BEGIN CERTIFICATE") != std::string::npos ||
               ccIsLikelyBase64CertLine(line));

    if (!(hasQ850 || hasDtmf || hasCert)) return NO;

    bool emitted = false;

    if (hasQ850) {
        const std::string &q850Text = line;
        try {
            std::regex q850Re(R"((Reason\s*:\s*Q\.850\s*;\s*cause\s*=\s*(\d+)(?:\s*;\s*text\s*=\s*\"?([^\"\r\n;]*)\"?)?))",
                              std::regex_constants::icase);
            auto sBegin = std::sregex_iterator(q850Text.begin(), q850Text.end(), q850Re);
            auto sEnd = std::sregex_iterator();
            for (auto it = sBegin; it != sEnd; ++it) {
                std::smatch mm = *it;
                int cause = std::stoi(mm.str(2));
                emitted = true;
                [self appendParserSeparator:@"sip"];
                [self appendParserSection:@"sip" title:@"SIP Reason (Q.850)"];
                [self appendParserField:@"sip" key:@"cause" value:[NSString stringWithFormat:@"%d", cause]];
                [self appendParserField:@"sip" key:@"meaning" value:ccQ850CauseMeaning(cause)];
                if (mm.size() >= 4 && !mm.str(3).empty()) {
                    [self appendParserField:@"sip"
                                        key:@"text"
                                      value:[NSString stringWithUTF8String:mm.str(3).c_str()]];
                }
            }
        } catch (...) {}
    }

    if (hasDtmf) {
        const std::string &dtmfText = line;
        try {
            std::regex tupleRe(R"((party[12]DTMF)\(\s*(\d+)\s+(\d+)\s+\(([^)]*)\)\s+(\d+)\s+(\d+)\s*\))",
                              std::regex_constants::icase);
            auto begin = std::sregex_iterator(dtmfText.begin(), dtmfText.end(), tupleRe);
            auto end = std::sregex_iterator();
            if (begin != end) {
                emitted = true;
                for (auto it = begin; it != end; ++it) {
                    std::smatch m = *it;
                    int enabled = std::stoi(m.str(2));
                    int method = std::stoi(m.str(3));
                    int flag1 = std::stoi(m.str(5));
                    int flag2 = std::stoi(m.str(6));
                    [self appendParserSeparator:@"dtmf"];
                    [self appendParserSection:@"dtmf"
                                        title:[NSString stringWithUTF8String:m.str(1).c_str()]];
                    [self appendParserField:@"dtmf" key:@"dtmf config"
                                      value:[NSString stringWithFormat:@"%@ (%d)", ccDtmfConfigMeaning(enabled), enabled]];
                    [self appendParserField:@"dtmf" key:@"dtmf method"
                                      value:[NSString stringWithFormat:@"%@ (%d)", ccDtmfMethodMeaning(method), method]];
                    [self appendParserField:@"dtmf" key:@"payload spec"
                                      value:ccTrimPayloadSpec(m.str(4))];
                    [self appendParserField:@"dtmf" key:@"wantDTMFreception" value:ccYesNoString(flag1)];
                    [self appendParserField:@"dtmf" key:@"provideOOB" value:ccYesNoString(flag2)];
                }
            } else {
                [self appendDebugLine:@"[dtmf] DTMF markers detected (use Parse for full breakdown)."];
            }
        } catch (...) {}
    }

    if (hasCert) {
        NSString *candidate = ccExtractCertificateCandidateNearPosition(doc, pos);
        if ((!candidate || candidate.length == 0) && ccIsLikelyBase64CertLine(line)) {
            candidate = ccExtractBase64NeighborhoodCertificateCandidate(doc, pos);
        }
        if (!candidate || candidate.length == 0) {
            candidate = [[NSString alloc] initWithBytes:line.data()
                                                 length:line.size()
                                               encoding:NSUTF8StringEncoding];
        }

        NSString *err = nil;
        NSString *summary = ccDecodeX509SummaryFromText(candidate, &err);
        if ((!summary || summary.length == 0) && hasCert) {
            NSString *docText = [[NSString alloc] initWithBytes:doc.data()
                                                         length:doc.size()
                                                       encoding:NSUTF8StringEncoding];
            summary = ccDecodeX509SummaryFromText(docText, &err);
        }
        if (summary.length > 0) {
            emitted = true;
            [self appendParserSeparator:@"cert"];
            [self appendParserSection:@"cert" title:@"X509 Certificate"];
            NSArray<NSString *> *lines = [summary componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
            NSInteger shown = 0;
            for (NSString *one in lines) {
                if (one.length == 0) continue;
                [self appendDebugLine:[NSString stringWithFormat:@"[cert]   %@", one]];
                shown++;
                if (shown >= 8) {
                    [self appendDebugLine:@"[cert]   ...(use Parse for full output)"];
                    break;
                }
            }
        } else if (err.length > 0) {
            [self appendDebugLine:[NSString stringWithFormat:@"[cert] Certificate-like content detected but could not decode: %@", err]];
        }
    }

    if (emitted) {
        gLastParsedHandle = (uintptr_t)h;
        gLastParsedLineStart = lineStart;
        gLastParsedLineText = line;
    }
    return emitted ? YES : NO;
}

- (void)actionDebugClear:(id)sender {
    (void)sender;
    gLastParsedHandle = 0;
    gLastParsedLineStart = -1;
    gLastParsedLineText.clear();
    if (_debugTextView)
        _debugTextView.string = gShowDiagnostics ? @"[debug] Cleared\n" : @"";
}

- (void)actionNext:(id)sender {
    NSInteger row = _tableView.selectedRow;
    if (row >= 0 && row < (NSInteger)gHighlights.size()) {
        const HighlightEntry &entry = gHighlights[(size_t)row];
        if (gotoPatternHighlight(true, entry.pattern)) return;
        gotoHighlight(true, entry.styleIndex);
        return;
    }
    gotoHighlight(true);
}

- (void)actionPrev:(id)sender {
    NSInteger row = _tableView.selectedRow;
    if (row >= 0 && row < (NSInteger)gHighlights.size()) {
        const HighlightEntry &entry = gHighlights[(size_t)row];
        if (gotoPatternHighlight(false, entry.pattern)) return;
        gotoHighlight(false, entry.styleIndex);
        return;
    }
    gotoHighlight(false);
}

// Presets

- (void)finishPresetLoad:(int)added label:(NSString *)label {
    applyAllHighlights();
    [self reloadTable];
    [self appendDebugLine:[NSString stringWithFormat:@"[debug] Preset \"%@\" loaded (%d new keyword(s)).",
                           label, added]];
}

- (void)loadBuiltinPresetIndex:(NSInteger)idx replace:(BOOL)replace {
    const auto &all = ccBuiltinPresets();
    if (idx < 0 || idx >= (NSInteger)all.size()) return;
    int added = ccMergeEntries(ccEntriesFromBuiltin(all[(size_t)idx]), replace);
    [self finishPresetLoad:added label:[NSString stringWithUTF8String:all[(size_t)idx].name]];
}

- (void)loadUserPresetNamed:(NSString *)name replace:(BOOL)replace {
    NSString *path = ccPresetPath(name);
    if (!path) return;
    bool ok = false;
    std::vector<HighlightEntry> entries = ccEntriesFromFile(path, &ok);
    if (!ok) {
        [self appendDebugLine:[NSString stringWithFormat:@"[debug] Preset \"%@\" is empty or unreadable.", name]];
        return;
    }
    int added = ccMergeEntries(entries, replace);
    [self finishPresetLoad:added label:name];
}

- (void)saveCurrentAsPresetNamed:(NSString *)rawName {
    NSString *name = ccSanitizePresetName(rawName);
    NSString *dir = ccPresetsDir();
    if (!name || !dir) {
        [self appendDebugLine:@"[debug] Preset not saved: invalid name."];
        return;
    }
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES attributes:nil error:nil];
    exportToPath(ccPresetPath(name).UTF8String);
    [self appendDebugLine:[NSString stringWithFormat:@"[debug] Preset \"%@\" saved (%lu keyword(s)).",
                           name, (unsigned long)gHighlights.size()]];
}

- (void)presetMenuAddBuiltin:(NSMenuItem *)item {
    [self loadBuiltinPresetIndex:item.tag replace:NO];
}

- (void)presetMenuReplaceBuiltin:(NSMenuItem *)item {
    [self loadBuiltinPresetIndex:item.tag replace:YES];
}

- (void)presetMenuAddUser:(NSMenuItem *)item {
    [self loadUserPresetNamed:item.representedObject replace:NO];
}

- (void)presetMenuReplaceUser:(NSMenuItem *)item {
    [self loadUserPresetNamed:item.representedObject replace:YES];
}

- (void)presetMenuDeleteUser:(NSMenuItem *)item {
    NSString *name = item.representedObject;
    NSString *path = ccPresetPath(name);
    if (!path) return;
    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = [NSString stringWithFormat:@"Delete preset \"%@\"?", name];
    a.informativeText = @"The preset file is removed. Your current keyword list is not changed.";
    [a addButtonWithTitle:@"Delete"];
    [a addButtonWithTitle:@"Cancel"];
    if ([a runModal] != NSAlertFirstButtonReturn) return;
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    [self appendDebugLine:[NSString stringWithFormat:@"[debug] Preset \"%@\" deleted.", name]];
}

- (void)presetMenuSaveCurrent:(id)sender {
    (void)sender;
    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = @"Save current keywords as preset";
    a.informativeText = @"Enter a name. Saving over an existing name replaces it.";
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 260, 24)];
    a.accessoryView = field;
    [a addButtonWithTitle:@"Save"];
    [a addButtonWithTitle:@"Cancel"];
    [a.window setInitialFirstResponder:field];
    if ([a runModal] != NSAlertFirstButtonReturn) return;
    [self saveCurrentAsPresetNamed:field.stringValue];
}

- (NSMenu *)buildPresetsMenu {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Presets"];
    menu.autoenablesItems = NO;

    // Each entry gets a submenu: Add to current / Replace current.
    NSMenuItem *hdr = [[NSMenuItem alloc] initWithTitle:@"Built-in sets" action:nil keyEquivalent:@""];
    hdr.enabled = NO;
    [menu addItem:hdr];
    const auto &builtin = ccBuiltinPresets();
    for (size_t i = 0; i < builtin.size(); i++) {
        NSMenuItem *top = [[NSMenuItem alloc] initWithTitle:[NSString stringWithUTF8String:builtin[i].name]
                                                     action:nil keyEquivalent:@""];
        NSMenu *sub = [[NSMenu alloc] init];
        NSMenuItem *add = [[NSMenuItem alloc] initWithTitle:@"Add to current list"
                                                     action:@selector(presetMenuAddBuiltin:) keyEquivalent:@""];
        add.target = self; add.tag = (NSInteger)i;
        NSMenuItem *rep = [[NSMenuItem alloc] initWithTitle:@"Replace current list"
                                                     action:@selector(presetMenuReplaceBuiltin:) keyEquivalent:@""];
        rep.target = self; rep.tag = (NSInteger)i;
        [sub addItem:add];
        [sub addItem:rep];
        top.submenu = sub;
        [menu addItem:top];
    }

    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *hdr2 = [[NSMenuItem alloc] initWithTitle:@"My sets" action:nil keyEquivalent:@""];
    hdr2.enabled = NO;
    [menu addItem:hdr2];

    NSArray<NSString *> *names = ccUserPresetNames();
    if (names.count == 0) {
        NSMenuItem *none = [[NSMenuItem alloc] initWithTitle:@"(none saved yet)" action:nil keyEquivalent:@""];
        none.enabled = NO;
        [menu addItem:none];
    }
    for (NSString *name in names) {
        NSMenuItem *top = [[NSMenuItem alloc] initWithTitle:name action:nil keyEquivalent:@""];
        NSMenu *sub = [[NSMenu alloc] init];
        NSMenuItem *add = [[NSMenuItem alloc] initWithTitle:@"Add to current list"
                                                     action:@selector(presetMenuAddUser:) keyEquivalent:@""];
        add.target = self; add.representedObject = name;
        NSMenuItem *rep = [[NSMenuItem alloc] initWithTitle:@"Replace current list"
                                                     action:@selector(presetMenuReplaceUser:) keyEquivalent:@""];
        rep.target = self; rep.representedObject = name;
        NSMenuItem *del = [[NSMenuItem alloc] initWithTitle:@"Delete preset..."
                                                     action:@selector(presetMenuDeleteUser:) keyEquivalent:@""];
        del.target = self; del.representedObject = name;
        [sub addItem:add];
        [sub addItem:rep];
        [sub addItem:[NSMenuItem separatorItem]];
        [sub addItem:del];
        top.submenu = sub;
        [menu addItem:top];
    }

    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *save = [[NSMenuItem alloc] initWithTitle:@"Save current keywords as preset..."
                                                  action:@selector(presetMenuSaveCurrent:) keyEquivalent:@""];
    save.target = self;
    save.enabled = !gHighlights.empty();
    [menu addItem:save];
    return menu;
}

- (void)actionShowPresets:(id)sender {
    NSView *anchor = [sender isKindOfClass:[NSView class]] ? (NSView *)sender : _btnPresets;
    NSMenu *menu = [self buildPresetsMenu];
    [menu popUpMenuPositioningItem:nil
                        atLocation:NSMakePoint(0, NSHeight(anchor.bounds) + 2)
                            inView:anchor];
}

- (void)actionOpen:(id)sender {
    NSOpenPanel *op = [NSOpenPanel openPanel];
    op.allowedFileTypes = @[@"cch", @"json"];
    op.title            = @"Open Highlight List";
    if ([op runModal] != NSModalResponseOK || !op.URL) return;
    importFromPath(op.URL.path.UTF8String);
    saveHighlights();
    applyAllHighlights();
    [self reloadTable];
}

- (void)actionSave:(id)sender {
    NSSavePanel *sp = [NSSavePanel savePanel];
    sp.allowedFileTypes     = @[@"cch"];
    sp.nameFieldStringValue = @"highlights.cch";
    sp.title                = @"Save Highlight List";
    if ([sp runModal] != NSModalResponseOK || !sp.URL) return;
    exportToPath(sp.URL.path.UTF8String);
}

@end  // CCPanelController

// Singleton panel instance
static CCPanelController *gPanel = nil;
static void *gDockPanelHandle = nullptr;
static bool  gDockPanelVisible = false;

static CCPanelController *ccEnsurePanel() {
    if (!gPanel) gPanel = [[CCPanelController alloc] init];
    return gPanel;
}

static void showPanel() {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gPanel) gPanel = [[CCPanelController alloc] init];

        if (!gDockPanelHandle) {
            NSView *v = [gPanel panelViewForDocking];
            if (v) {
                gDockPanelHandle = (void *)g_nppData._sendMessage(
                    g_nppData._nppHandle,
                    NPPM_DMM_REGISTERPANEL,
                    (uintptr_t)v,
                    (intptr_t)"SmartHighlight");
                if (gDockPanelHandle) {
                    // Declare restore metadata so a panel visible at quit
                    // reopens at the next launch via "Toggle SmartHighlight
                    // Panel" (cmdIndex 0 — this toggle itself). Older hosts
                    // return 0; ignored.
                    NppPanelInfo info;
                    info.moduleName = "SmartHighlightNPP";
                    info.cmdIndex   = 0;
                    g_nppData._sendMessage(
                        g_nppData._nppHandle,
                        NPPM_DMM_SETPANELINFO,
                        (uintptr_t)gDockPanelHandle,
                        (intptr_t)&info);
                }
            }
        }

        if (gDockPanelHandle) {
            gDockPanelVisible = !gDockPanelVisible;
            g_nppData._sendMessage(
                g_nppData._nppHandle,
                gDockPanelVisible ? NPPM_DMM_SHOWPANEL : NPPM_DMM_HIDEPANEL,
                (uintptr_t)gDockPanelHandle,
                0);
            if (gDockPanelVisible) {
                [gPanel reloadTable];
            }
            return;
        }

        // Fallback for hosts that don't support dock panels.
        [gPanel show];
    });
}

// Deferred apply on document open / buffer switch
static void deferredApply(int retriesLeft, int ticket) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 80 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        if (ticket != gApplyTicket.load()) return;
        NppHandle h = curScintilla();
        if (!h) {
            if (retriesLeft > 0) deferredApply(retriesLeft - 1, ticket);
            return;
        }
        setupIndicators(h);
        if (sci(h, SCI_GETLENGTH) == 0) {
            if (retriesLeft > 0) deferredApply(retriesLeft - 1, ticket);
            return;
        }
        if (ccActivateScopeForCurrentBuffer() && gPanel) [gPanel refreshScopeUI];
        applyAllHighlights();
    });
}

static void requestDeferredApply(int retriesLeft) {
    int ticket = gApplyTicket.fetch_add(1) + 1;
    deferredApply(retriesLeft, ticket);
}

// ── Hover call-tips (Q.850 / DTMF meaning) ───────────────────────────────────
static NSString *ccHoverTipForLine(const std::string &line, size_t off) {
    static const std::regex q850Re(R"(Reason\s*:\s*Q\.850\s*;\s*cause\s*=\s*(\d+))",
                                   std::regex_constants::icase);
    static const std::regex dtmfRe(R"((party[12]DTMF)\(\s*(\d+)\s+(\d+)\s+\(([^)]*)\)\s+(\d+)\s+(\d+)\s*\))",
                                   std::regex_constants::icase);
    try {
        for (auto it = std::sregex_iterator(line.begin(), line.end(), q850Re);
             it != std::sregex_iterator(); ++it) {
            size_t s = (size_t)it->position(), e = s + (size_t)it->length();
            if (off < s || off >= e) continue;
            int cause = std::stoi(it->str(1));
            return [NSString stringWithFormat:@"Q.850 cause %d\n%@", cause, ccQ850CauseMeaning(cause)];
        }
        for (auto it = std::sregex_iterator(line.begin(), line.end(), dtmfRe);
             it != std::sregex_iterator(); ++it) {
            size_t s = (size_t)it->position(), e = s + (size_t)it->length();
            if (off < s || off >= e) continue;
            int cfg = std::stoi(it->str(2));
            int method = std::stoi(it->str(3));
            return [NSString stringWithFormat:@"%s\nDTMF config: %@ (%d)\nDTMF method: %@ (%d)\nwantDTMFreception: %@  provideOOB: %@",
                    it->str(1).c_str(),
                    ccDtmfConfigMeaning(cfg), cfg,
                    ccDtmfMethodMeaning(method), method,
                    ccYesNoString(std::stoi(it->str(5))), ccYesNoString(std::stoi(it->str(6)))];
        }
    } catch (...) {}
    return nil;
}

static void ccHandleDwellStart(NppHandle h, intptr_t pos) {
    if (!gCallTipsEnabled || !h || pos < 0) return;
    intptr_t line = sci(h, SCI_LINEFROMPOSITION, (uintptr_t)pos);
    intptr_t ls = sci(h, SCI_POSITIONFROMLINE, (uintptr_t)line);
    intptr_t le = sci(h, SCI_GETLINEENDPOSITION, (uintptr_t)line);
    if (le <= ls || le - ls > 8192 || pos < ls || pos > le) return;
    std::string text = getTextRange(h, ls, le);
    NSString *tip = ccHoverTipForLine(text, (size_t)(pos - ls));
    if (!tip) return;
    sci(h, SCI_CALLTIPSHOW, (uintptr_t)pos, (intptr_t)tip.UTF8String);
}

// ── Cisco log detection (suggests the CiscoCollab language) ──────────────────
static std::set<uintptr_t> gLangHintedBuffers;

static bool ccLooksLikeCiscoLog(NppHandle h) {
    intptr_t len = sci(h, SCI_GETLENGTH);
    if (len <= 0) return false;
    std::string head = getTextRange(h, 0, std::min<intptr_t>(len, 64 * 1024));
    static const char *kMarkers[] = {"SdlSig-", "CcT302", "SIP/2.0", "csf.", "party1DTMF",
                                     "CtiDeviceOpenDeviceReq", "StationT302", "<saml"};
    int hits = 0;
    for (const char *m : kMarkers)
        if (head.find(m) != std::string::npos) hits++;
    return hits >= 2;
}

static void ccMaybeHintCiscoLanguage(NppHandle h, uintptr_t bufferId);

// ── Right-click menu integration ─────────────────────────────────────────────
static CCPanelController *ccEnsurePanel();
static NSString *const kShMenuMarker = @"SmartHighlightMenuItem";

static NSMenu *ccDecorateContextMenu(NSMenu *menu);
static const void *kShMenuProxyKey = &kShMenuProxyKey;

// Forwards everything to the host's menu delegate, then re-adds our item
// after the host has rebuilt the menu on open.
@interface SHMenuDelegateProxy : NSObject <NSMenuDelegate>
@property (weak) id<NSMenuDelegate> original;
@end

@implementation SHMenuDelegateProxy
- (BOOL)respondsToSelector:(SEL)sel {
    return [super respondsToSelector:sel] || [self.original respondsToSelector:sel];
}
- (id)forwardingTargetForSelector:(SEL)sel {
    return [self.original respondsToSelector:sel] ? self.original : nil;
}
- (void)menuNeedsUpdate:(NSMenu *)menu {
    if ([self.original respondsToSelector:@selector(menuNeedsUpdate:)])
        [self.original menuNeedsUpdate:menu];
    ccDecorateContextMenu(menu);
}
- (void)menuWillOpen:(NSMenu *)menu {
    if ([self.original respondsToSelector:@selector(menuWillOpen:)])
        [self.original menuWillOpen:menu];
    ccDecorateContextMenu(menu);
}
@end

static bool gLoggedMenuInfo = false;

static NSMenu *ccDecorateContextMenu(NSMenu *menu) {
    if (!menu) menu = [[NSMenu alloc] initWithTitle:@""];
    if (![menu.delegate isKindOfClass:[SHMenuDelegateProxy class]]) {
        if (!gLoggedMenuInfo) {
            gLoggedMenuInfo = true;
            [ccEnsurePanel() appendDebugLine:[NSString stringWithFormat:
                @"[debug] Host menu delegate: %@, %ld item(s).",
                menu.delegate ? NSStringFromClass([(NSObject *)menu.delegate class]) : @"none",
                (long)menu.numberOfItems]];
        }
        SHMenuDelegateProxy *proxy = [[SHMenuDelegateProxy alloc] init];
        proxy.original = menu.delegate;
        objc_setAssociatedObject(menu, kShMenuProxyKey, proxy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        menu.delegate = proxy;
    }
    for (NSInteger i = menu.numberOfItems - 1; i >= 0; i--) {
        NSMenuItem *it = [menu itemAtIndex:i];
        if ([it.representedObject isEqual:kShMenuMarker]) [menu removeItemAtIndex:i];
    }
    CCPanelController *p = ccEnsurePanel();

    NSMenu *sub = [[NSMenu alloc] initWithTitle:@"SmartHighlight"];
    static const int kQuickStyles[5] = {0, 1, 2, 6, 8};   // Blue, Green, Orange, Violet, Red
    for (int q = 0; q < 5; q++) {
        int si = kQuickStyles[q];
        NSString *title = [NSString stringWithFormat:@"Highlight in %s", kStyleNames[si]];
        NSMenuItem *mi = [[NSMenuItem alloc] initWithTitle:title
                                                    action:@selector(quickHighlight:)
                                             keyEquivalent:@""];
        mi.target = p;
        mi.tag = si;
        NSImage *sw = [NSImage imageWithSize:NSMakeSize(12, 12) flipped:NO
                                drawingHandler:^BOOL(NSRect r) {
            [styleNSColor(si) setFill];
            [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r, 1, 1) xRadius:2 yRadius:2] fill];
            return YES;
        }];
        mi.image = sw;
        [sub addItem:mi];
    }
    [sub addItem:[NSMenuItem separatorItem]];
    struct { NSString *title; SEL sel; } rows[] = {
        {@"Parse Line (Q.850 / DTMF / Cert)",  @selector(actionDebugParse:)},
        {@"Format Selection as XML / SAML",    @selector(actionSamlFormat:)},
        {@"Extract Archive...",                @selector(actionExtractNested:)},
    };
    for (const auto &r : rows) {
        NSMenuItem *mi = [[NSMenuItem alloc] initWithTitle:r.title action:r.sel keyEquivalent:@""];
        mi.target = p;
        [sub addItem:mi];
    }

    if (menu.numberOfItems > 0) {
        NSMenuItem *sep = [NSMenuItem separatorItem];
        sep.representedObject = kShMenuMarker;
        [menu addItem:sep];
    }
    NSMenuItem *top = [[NSMenuItem alloc] initWithTitle:@"SmartHighlight" action:nil keyEquivalent:@""];
    top.submenu = sub;
    top.representedObject = kShMenuMarker;
    [menu addItem:top];
    return menu;
}

typedef NSMenu *(*ShMenuIMP)(id, SEL, NSEvent *);
static NSMutableSet<NSString *> *gHookedMenuClasses = nil;
static id gContextMonitor = nil;

static void ccHookMenuForEvent(Class cls) {
    if (!gHookedMenuClasses) gHookedMenuClasses = [NSMutableSet set];
    NSString *key = NSStringFromClass(cls);
    if ([gHookedMenuClasses containsObject:key]) return;
    SEL sel = @selector(menuForEvent:);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    ShMenuIMP orig = (ShMenuIMP)method_getImplementation(m);
    IMP repl = imp_implementationWithBlock(^NSMenu *(id self_, NSEvent *ev) {
        return ccDecorateContextMenu(orig(self_, sel, ev));
    });
    class_replaceMethod(cls, sel, repl, method_getTypeEncoding(m));
    [gHookedMenuClasses addObject:key];
}

static bool ccMenuLooksLikeEditorMenu(NSMenu *m) {
    for (NSMenuItem *it in m.itemArray) {
        if ([it.title isEqualToString:@"Plugin Commands"] ||
            [it.title hasPrefix:@"Style All Occurrences"])
            return true;
    }
    return false;
}

static NSMutableSet<NSString *> *gProbedMenuClasses = nil;
static NSMutableSet<NSString *> *gLoggedChains = nil;

// The editor view's class is unknown at build time, so on a right-click find the
// view in the hit chain whose menuForEvent: returns the host's editor menu
// (it contains "Plugin Commands") and hook that class.
static void ccInstallContextMenuMonitor() {
    if (gContextMonitor) return;
    gContextMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:
                       (NSEventMaskRightMouseDown | NSEventMaskLeftMouseDown)
        handler:^NSEvent *(NSEvent *e) {
            if (e.type == NSEventTypeLeftMouseDown &&
                !(e.modifierFlags & NSEventModifierFlagControl)) return e;
            NSView *cv = e.window.contentView;
            if (!cv) return e;
            NSView *hit = [cv hitTest:[cv.superview convertPoint:e.locationInWindow fromView:nil]];
            if (!gProbedMenuClasses) gProbedMenuClasses = [NSMutableSet set];
            NSMutableArray<NSString *> *chain = [NSMutableArray array];
            for (NSView *v = hit; v; v = v.superview) {
                NSString *n = NSStringFromClass([v class]);
                [chain addObject:n];
                if ([gProbedMenuClasses containsObject:n]) continue;
                [gProbedMenuClasses addObject:n];
                NSMenu *probe = nil;
                @try { probe = [v menuForEvent:e]; } @catch (...) {}
                if (probe && ccMenuLooksLikeEditorMenu(probe)) {
                    ccHookMenuForEvent([v class]);
                    [ccEnsurePanel() appendDebugLine:
                        [NSString stringWithFormat:@"[debug] Right-click menu hooked on %@.", n]];
                }
            }
            if (!gLoggedChains) gLoggedChains = [NSMutableSet set];
            NSString *joined = [chain componentsJoinedByString:@" < "];
            if (![gHookedMenuClasses count] && ![gLoggedChains containsObject:joined]) {
                [gLoggedChains addObject:joined];
                [ccEnsurePanel() appendDebugLine:
                    [NSString stringWithFormat:@"[debug] Right-click: no editor menu found. Views: %@", joined]];
            }
            return e;
        }];
}

static void ccMaybeHintCiscoLanguage(NppHandle h, uintptr_t bufferId) {
    if (!gAutoLanguageHint || !gPanel || !h || bufferId == 0) return;
    if (gLangHintedBuffers.count(bufferId)) return;
    if (!ccLooksLikeCiscoLog(h)) return;
    gLangHintedBuffers.insert(bufferId);

    NSString *dir = ccNextpadUserDefineLangDir();
    bool installed = dir && [[NSFileManager defaultManager]
        fileExistsAtPath:[dir stringByAppendingPathComponent:@"CiscoCollab.xml"]];
    NSString *msg = installed
        ? @"[debug] This looks like a Cisco log. Use Language > CiscoCollab for syntax coloring."
        : @"[debug] This looks like a Cisco log. Run Plugins > SmartHighlight > Install/Update Cisco Language (UDL), then Language > CiscoCollab.";
    // Only a log hint: the host's set-language message is not part of the documented macOS header.
    [ccEnsurePanel() appendDebugLine:msg];
}

// ── Phone control (prototype) ────────────────────────────────────────────────
// Talks to a Cisco IP phone's /CGI/Screenshot and /CGI/Execute endpoints.
// The phone validates requests through the CUCM authentication URL, so the
// credentials are those of a CUCM user that has the phone under Controlled Devices.
static NSString *const kPhoneKeychainService = @"SmartHighlight Phone Control";

struct CCPhoneKey { const char *label; const char *key; };
// Same grid and key names as the browser extension (Unlock/Reset are omitted: the extension
// itself does not implement them). "Buzz" is a Play: command, handled in keyPressed:.
static const CCPhoneKey kPhoneCmdGrid[4][5] = {
    {{"Messages","Messages"}, {"NavUp","NavUp"},         {"Directories","Directories"}, {"VolUp","VolUp"}, {"Buzz","Buzz"}},
    {{"NavLeft","NavLeft"},   {"NavSelect","NavSelect"}, {"NavRight","NavRight"},       {"VolDwn","VolDwn"}, {nullptr,nullptr}},
    {{"NavBack","NavBack"},   {"NavDwn","NavDwn"},       {"Applications","Applications"}, {"Settings","Settings"}, {nullptr,nullptr}},
    {{"Speaker","Speaker"},   {"Headset","Headset"},     {"Mute","Mute"},               {nullptr,nullptr}, {nullptr,nullptr}}};
static const CCPhoneKey kPhoneDialKeys[] = {
    {"1","KeyPad1"}, {"2","KeyPad2"}, {"3","KeyPad3"},
    {"4","KeyPad4"}, {"5","KeyPad5"}, {"6","KeyPad6"},
    {"7","KeyPad7"}, {"8","KeyPad8"}, {"9","KeyPad9"},
    {"*","KeyPadStar"}, {"0","KeyPad0"}, {"#","KeyPadPound"}};

// Phone screen click areas, as fractions of the screen (origin top-left): softkeys along the
// bottom, line keys on the left half, session keys on the right half. Same idea as the browser
// extension, which hard-codes it for a 533x320 screen.
static NSString *ccPhoneKeyForScreenPoint(CGFloat fx, CGFloat fy) {
    if (fy >= 285.0 / 320.0) {
        int i = (int)(fx * 4.0);
        if (i < 0) i = 0;
        if (i > 3) i = 3;
        return [NSString stringWithFormat:@"Soft%d", i + 1];
    }
    if (fy >= 45.0 / 320.0 && fy < 275.0 / 320.0) {
        int row = (int)((fy * 320.0 - 45.0) / 46.0);
        if (row < 0) row = 0;
        if (row > 4) row = 4;
        return [NSString stringWithFormat:@"%@%d", fx < 0.5 ? @"Line" : @"Session", row + 1];
    }
    return nil;
}

@interface CCFlatButton : NSButton
@end

@implementation CCFlatButton
- (instancetype)initWithTitle:(NSString *)title target:(id)target action:(SEL)action {
    self = [super initWithFrame:NSZeroRect];
    if (self) {
        self.title = title;
        self.target = target;
        self.action = action;
        self.bordered = NO;
        self.wantsLayer = YES;
        self.layer.borderWidth = 1;
        self.font = [NSFont systemFontOfSize:13 weight:NSFontWeightBold];
        [self applyAppearance:NO];
    }
    return self;
}

- (void)applyAppearance:(BOOL)hover {
    NSColor *fill = hover ? [NSColor colorWithCalibratedRed:0.40 green:0.80 blue:0.67 alpha:1.0]
                          : [NSColor colorWithCalibratedWhite:0.94 alpha:1.0];
    self.layer.backgroundColor = fill.CGColor;
    self.layer.borderColor = [NSColor colorWithCalibratedWhite:0.78 alpha:1.0].CGColor;
    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.alignment = NSTextAlignmentCenter;
    self.attributedTitle = [[NSAttributedString alloc] initWithString:self.title attributes:@{
        NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:0.35 alpha:1.0],
        NSFontAttributeName: self.font ?: [NSFont boldSystemFontOfSize:13],
        NSParagraphStyleAttributeName: ps}];
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *a in self.trackingAreas) [self removeTrackingArea:a];
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:self.bounds
        options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInActiveApp owner:self userInfo:nil]];
}
- (void)mouseEntered:(NSEvent *)e { (void)e; [self applyAppearance:YES]; }
- (void)mouseExited:(NSEvent *)e  { (void)e; [self applyAppearance:NO]; }
@end

// Top-left origin container, so absolute layout matches the browser page.
@interface CCFlippedView : NSView
@end
@implementation CCFlippedView
- (BOOL)isFlipped { return YES; }
@end

// Phone screen: shows the screenshot and reports clicks as fractions of the image.
@interface CCPhoneScreenView : NSImageView
@property (copy) void (^onClickFraction)(CGFloat fx, CGFloat fy);
@end
@implementation CCPhoneScreenView
- (BOOL)isFlipped { return YES; }
- (void)mouseDown:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    NSSize b = self.bounds.size;
    if (b.width <= 0 || b.height <= 0 || !self.onClickFraction) return;
    self.onClickFraction(p.x / b.width, p.y / b.height);
}
@end

static NSString *ccPhoneConfigPath() {
    if (g_configPath.empty()) return nil;
    NSString *base = [[NSString stringWithUTF8String:g_configPath.c_str()] stringByDeletingLastPathComponent];
    return [base stringByAppendingPathComponent:@"SmartHighlight_phone.json"];
}

static NSString *ccPhoneKeychainAccount(NSString *user, NSString *host) {
    return [NSString stringWithFormat:@"%@@%@", user, host];
}

static NSString *ccPhoneKeychainGet(NSString *account) {
    NSDictionary *q = @{(__bridge id)kSecClass:       (__bridge id)kSecClassGenericPassword,
                        (__bridge id)kSecAttrService: kPhoneKeychainService,
                        (__bridge id)kSecAttrAccount: account,
                        (__bridge id)kSecReturnData:  @YES,
                        (__bridge id)kSecMatchLimit:  (__bridge id)kSecMatchLimitOne};
    CFTypeRef out = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &out) != errSecSuccess || !out) return nil;
    NSData *d = CFBridgingRelease(out);
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}

// Empty password removes the item.
static void ccPhoneKeychainSet(NSString *account, NSString *password) {
    NSDictionary *base = @{(__bridge id)kSecClass:       (__bridge id)kSecClassGenericPassword,
                           (__bridge id)kSecAttrService: kPhoneKeychainService,
                           (__bridge id)kSecAttrAccount: account};
    SecItemDelete((__bridge CFDictionaryRef)base);
    if (password.length == 0) return;
    NSMutableDictionary *add = [base mutableCopy];
    add[(__bridge id)kSecValueData] = [password dataUsingEncoding:NSUTF8StringEncoding];
    SecItemAdd((__bridge CFDictionaryRef)add, NULL);
}

// Returns a readable message when the phone replied with <CiscoIPPhoneError Number="n" />, else nil.
// Codes follow Cisco's IP Phone Services docs as remembered: 1 = parse error, 2 = framing,
// 3 = internal, 4 = authentication error. Verify against Cisco's documentation.
static NSString *ccPhoneErrorFromBody(NSData *data) {
    if (data.length == 0 || data.length > 512) return nil;
    NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (![s containsString:@"CiscoIPPhoneError"]) return nil;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"Number=\"(\\d+)\"" options:0 error:nil];
    NSTextCheckingResult *m = [re firstMatchInString:s options:0 range:NSMakeRange(0, s.length)];
    int n = m ? [[s substringWithRange:[m rangeAtIndex:1]] intValue] : -1;
    switch (n) {
        case 4:  return @"Phone error 4 (authentication): the phone did not accept this user for this device. Check that the user has this exact phone under Controlled Devices, that the phone has re-read its configuration (reset it after changing Controlled Devices), and that its Authentication URL reaches CUCM.";
        case 1:  return @"Phone error 1: the phone could not parse the request.";
        case 2:  return @"Phone error 2: request framing error.";
        case 3:  return @"Phone error 3: internal phone error.";
        default: return [NSString stringWithFormat:@"Phone returned an error (%@).", s];
    }
}

// The phone answers each Execute item with <ResponseItem URL=".." Data=".." Status="n" />.
// Returns a short description, plus whether the item was refused (Status other than 0 or missing).
static NSString *ccPhoneResponseSummary(NSData *data, BOOL *refused) {
    if (refused) *refused = NO;
    if (data.length == 0 || data.length > 4096) return nil;
    NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (![s containsString:@"<ResponseItem"]) return nil;
    NSRegularExpression *re = [NSRegularExpression
        regularExpressionWithPattern:@"<ResponseItem\\s+URL=\"([^\"]*)\"\\s+Data=\"([^\"]*)\"\\s+Status=\"(\\d+)\""
                             options:0 error:nil];
    NSTextCheckingResult *m = [re firstMatchInString:s options:0 range:NSMakeRange(0, s.length)];
    if (!m) return nil;
    NSString *url = [s substringWithRange:[m rangeAtIndex:1]];
    NSString *dat = [s substringWithRange:[m rangeAtIndex:2]];
    int st = [[s substringWithRange:[m rangeAtIndex:3]] intValue];
    if (refused) *refused = (st != 0);
    return [NSString stringWithFormat:@"%@ -> %@ (status %d)", url, dat.length ? dat : @"ok", st];
}

static NSString *ccPhoneXmlEscape(NSString *s) {
    NSString *r = [s stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"];
    r = [r stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];
    r = [r stringByReplacingOccurrencesOfString:@">" withString:@"&gt;"];
    return [r stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];
}

// Key names are alphanumeric only (Soft1, KeyPad5, NavSelect, ...).
static bool ccPhoneIsValidKeyName(NSString *k) {
    if (k.length == 0 || k.length > 24) return false;
    return [k rangeOfCharacterFromSet:[[NSCharacterSet alphanumericCharacterSet] invertedSet]].location == NSNotFound;
}

// Digits, letters and the usual dial-pattern symbols; '+' is sent URL-encoded.
static NSString *ccPhoneCleanDialString(NSString *s) {
    NSMutableCharacterSet *ok = [[NSCharacterSet alphanumericCharacterSet] mutableCopy];
    [ok addCharactersInString:@"*#+!.,-"];
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if ([ok characterIsMember:c]) [out appendFormat:@"%C", c];
    }
    return [out stringByReplacingOccurrencesOfString:@"+" withString:@"%2B"];
}

@interface CCPhoneController : NSObject <NSWindowDelegate, NSURLSessionDelegate>
@property (strong) NSPanel *panel;
@property (strong) NSTextField *ipField, *userField, *dialField, *macroField, *textField, *mcastField, *statusLabel, *cmdLabel;
@property (strong) NSSecureTextField *passField;
@property (strong) NSButton *httpsCheck, *rememberCheck, *connectButton;
@property (strong) NSImageView *screenView;
@property (strong) NSTimer *timer;
@property (strong) NSURLSession *session, *cmdSession;
@property (copy) NSString *host, *user, *pass, *baseURL, *authHeader;
@property (assign) BOOL useHTTPS, connected, screenInFlight, screenPending;
@property (assign) NSInteger macroGeneration, refreshToken;
- (void)toggle;
@end

@implementation CCPhoneController

- (instancetype)init {
    self = [super init];
    if (self) [self buildPanel];
    return self;
}

- (CCFlatButton *)flatButton:(NSString *)title key:(NSString *)key frame:(NSRect)f {
    CCFlatButton *b = [[CCFlatButton alloc] initWithTitle:title target:self action:@selector(keyPressed:)];
    b.identifier = key;
    b.frame = f;
    return b;
}

- (CCFlatButton *)flatAction:(NSString *)title action:(SEL)sel frame:(NSRect)f {
    CCFlatButton *b = [[CCFlatButton alloc] initWithTitle:title target:self action:sel];
    b.frame = f;
    return b;
}

- (NSTextField *)flatField:(NSTextField *)field placeholder:(NSString *)ph frame:(NSRect)f {
    field.placeholderString = ph;
    field.font = [NSFont systemFontOfSize:13 weight:NSFontWeightBold];
    field.textColor = [NSColor colorWithCalibratedWhite:0.35 alpha:1.0];
    field.bezeled = NO;
    field.drawsBackground = YES;
    field.backgroundColor = [NSColor whiteColor];
    field.wantsLayer = YES;
    field.layer.borderWidth = 1;
    field.layer.borderColor = [NSColor colorWithCalibratedWhite:0.78 alpha:1.0].CGColor;
    field.frame = f;
    return field;
}

- (void)screenClicked:(CGFloat)fx y:(CGFloat)fy {
    NSString *key = ccPhoneKeyForScreenPoint(fx, fy);
    if (key) [self sendKey:key];
}

// Layout constants follow the browser extension: screen 534x322 on the left, a 3x4 keypad
// (72x72) to its right, then a grid of 142x42 command buttons and input rows below.
- (void)buildPanel {
    const CGFloat W = 820, pad = 12;
    _panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(160, 160, W, 840)
                                        styleMask:NSWindowStyleMaskUtilityWindow | NSWindowStyleMaskTitled |
                                                  NSWindowStyleMaskClosable
                                          backing:NSBackingStoreBuffered defer:NO];
    _panel.title = @"Phone Control (prototype)";
    _panel.delegate = self;
    _panel.hidesOnDeactivate = NO;
    _panel.floatingPanel = YES;
    _panel.releasedWhenClosed = NO;
    [_panel setFrameAutosaveName:@"SmartHighlightPhonePanel3"];

    CCFlippedView *cv = [[CCFlippedView alloc] initWithFrame:NSMakeRect(0, 0, W, 840)];
    _panel.contentView = cv;
    CGFloat y = pad;

    // Connection (native controls)
    _ipField = [NSTextField textFieldWithString:@""];
    _ipField.placeholderString = @"Phone IP or hostname";
    _ipField.frame = NSMakeRect(pad, y, 330, 24);
    _httpsCheck = [NSButton checkboxWithTitle:@"HTTPS" target:nil action:nil];
    _httpsCheck.frame = NSMakeRect(pad + 340, y, 70, 24);
    _userField = [NSTextField textFieldWithString:@""];
    _userField.placeholderString = @"CUCM user";
    _userField.frame = NSMakeRect(pad + 420, y, 180, 24);
    _passField = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(pad + 610, y, 186, 24)];
    _passField.placeholderString = @"Password";
    [cv addSubview:_ipField]; [cv addSubview:_httpsCheck]; [cv addSubview:_userField]; [cv addSubview:_passField];
    y += 32;
    _rememberCheck = [NSButton checkboxWithTitle:@"Remember in Keychain" target:nil action:nil];
    _rememberCheck.frame = NSMakeRect(pad, y, 220, 24);
    _connectButton = [NSButton buttonWithTitle:@"Connect" target:self action:@selector(connectPressed:)];
    _connectButton.bezelStyle = NSBezelStyleRounded;
    _connectButton.frame = NSMakeRect(pad + 700, y - 2, 96, 28);
    NSButton *refresh = [NSButton buttonWithTitle:@"Refresh screen" target:self action:@selector(refreshPressed:)];
    refresh.bezelStyle = NSBezelStyleRounded;
    refresh.frame = NSMakeRect(pad + 580, y - 2, 112, 28);
    [cv addSubview:_rememberCheck]; [cv addSubview:_connectButton]; [cv addSubview:refresh];
    y += 36;

    // Screen (click areas map to softkeys, lines and sessions) and keypad
    CCPhoneScreenView *screen = [[CCPhoneScreenView alloc] initWithFrame:NSMakeRect(pad, y, 534, 322)];
    screen.imageScaling = NSImageScaleAxesIndependently;
    screen.wantsLayer = YES;
    screen.layer.borderWidth = 1;
    screen.layer.borderColor = [NSColor colorWithCalibratedWhite:0.78 alpha:1.0].CGColor;
    __weak CCPhoneController *weakSelf = self;
    screen.onClickFraction = ^(CGFloat fx, CGFloat fy) { [weakSelf screenClicked:fx y:fy]; };
    _screenView = screen;
    [cv addSubview:screen];

    const CGFloat kx = pad + 534 + 12, kw = 74, kh = 74, kg = 8;
    for (int r = 0; r < 4; r++)
        for (int c = 0; c < 3; c++) {
            const CCPhoneKey &k = kPhoneDialKeys[r * 3 + c];
            [cv addSubview:[self flatButton:[NSString stringWithUTF8String:k.label]
                                        key:[NSString stringWithUTF8String:k.key]
                                      frame:NSMakeRect(kx + c * (kw + kg), y + r * (kh + kg), kw, kh)]];
        }
    y += 322 + 12;

    // Status lines
    _statusLabel = [NSTextField labelWithString:@"Not connected."];
    _statusLabel.font = [NSFont systemFontOfSize:11];
    _statusLabel.textColor = [NSColor secondaryLabelColor];
    _statusLabel.lineBreakMode = NSLineBreakByWordWrapping;
    _statusLabel.maximumNumberOfLines = 3;
    _statusLabel.frame = NSMakeRect(pad, y, W - 2 * pad, 42);
    [cv addSubview:_statusLabel];
    y += 44;
    _cmdLabel = [NSTextField labelWithString:@"Last command: -"];
    _cmdLabel.font = [NSFont systemFontOfSize:11];
    _cmdLabel.textColor = [NSColor secondaryLabelColor];
    _cmdLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _cmdLabel.frame = NSMakeRect(pad, y, W - 2 * pad, 16);
    [cv addSubview:_cmdLabel];
    y += 26;

    // Command grid (5 columns, 142x42, 10px gaps)
    const CGFloat bw = 142, bh = 42, bg = 10;
    for (int r = 0; r < 4; r++)
        for (int c = 0; c < 5; c++) {
            const CCPhoneKey &k = kPhoneCmdGrid[r][c];
            if (!k.label) continue;
            [cv addSubview:[self flatButton:[NSString stringWithUTF8String:k.label]
                                        key:[NSString stringWithUTF8String:k.key]
                                      frame:NSMakeRect(pad + c * (bw + bg), y + r * (bh + bg), bw, bh)]];
        }
    y += 4 * (bh + bg) + 14;

    // Input rows: button (142) + field (294), as in the browser
    _dialField = [NSTextField textFieldWithString:@""];
    _macroField = [NSTextField textFieldWithString:@""];
    _mcastField = [NSTextField textFieldWithString:@""];
    _textField = [NSTextField textFieldWithString:@""];
    const CGFloat fx = pad + bw + bg, fw = 294;
    [cv addSubview:[self flatAction:@"Make Call" action:@selector(dialPressed:) frame:NSMakeRect(pad, y, bw, bh)]];
    [cv addSubview:[self flatField:_dialField placeholder:@"Number or dial pattern" frame:NSMakeRect(fx, y, fw, bh)]];
    y += bh + 16;
    [cv addSubview:[self flatAction:@"Run Macro" action:@selector(macroPressed:) frame:NSMakeRect(pad, y, bw, bh)]];
    [cv addSubview:[self flatField:_macroField placeholder:@"Settings, Pause, KeyPad5" frame:NSMakeRect(fx, y, fw, bh)]];
    y += bh + 16;
    [cv addSubview:[self flatAction:@"Join Audio" action:@selector(mcastPressed:) frame:NSMakeRect(pad, y, bw, bh)]];
    [cv addSubview:[self flatField:_mcastField placeholder:@"e.g. 239.1.1.13:20480" frame:NSMakeRect(fx, y, fw, bh)]];
    [cv addSubview:[self flatAction:@"Stop Audio" action:@selector(mcastStopPressed:)
                              frame:NSMakeRect(fx + fw + bg, y, bw, bh)]];
    y += bh + 16;
    [cv addSubview:[self flatAction:@"Display Text" action:@selector(textPressed:) frame:NSMakeRect(pad, y, bw, bh)]];
    [cv addSubview:[self flatField:_textField placeholder:@"Message on the phone screen" frame:NSMakeRect(fx, y, fw, bh)]];
    y += bh + pad;

    [_panel setContentSize:NSMakeSize(W, y)];
    [self loadConfig];
}

- (void)loadConfig {
    NSData *d = ccPhoneConfigPath() ? [NSData dataWithContentsOfFile:ccPhoneConfigPath()] : nil;
    NSDictionary *c = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    if (![c isKindOfClass:[NSDictionary class]]) return;
    _ipField.stringValue   = c[@"host"] ?: @"";
    _userField.stringValue = c[@"user"] ?: @"";
    _httpsCheck.state = [c[@"https"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    BOOL remember = [c[@"remember"] boolValue];
    _rememberCheck.state = remember ? NSControlStateValueOn : NSControlStateValueOff;
    if (remember && _ipField.stringValue.length && _userField.stringValue.length) {
        NSString *pw = ccPhoneKeychainGet(ccPhoneKeychainAccount(_userField.stringValue, _ipField.stringValue));
        if (pw) _passField.stringValue = pw;
    }
}

- (void)saveConfig {
    NSDictionary *c = @{@"host": _host ?: @"", @"user": _user ?: @"",
                        @"https": @(_useHTTPS),
                        @"remember": @(_rememberCheck.state == NSControlStateValueOn)};
    NSData *d = [NSJSONSerialization dataWithJSONObject:c options:NSJSONWritingPrettyPrinted error:nil];
    if (d && ccPhoneConfigPath()) [d writeToFile:ccPhoneConfigPath() atomically:YES];
}

- (void)toggle {
    if (_panel.visible) [_panel orderOut:nil];
    else [_panel makeKeyAndOrderFront:nil];
}

- (void)windowWillClose:(NSNotification *)n {
    (void)n;
    [self disconnect];
}

// ── Networking ───────────────────────────────────────────────────────────────

- (void)setStatus:(NSString *)s {
    dispatch_async(dispatch_get_main_queue(), ^{ self.statusLabel.stringValue = s ?: @""; });
}

- (void)disconnect {
    [_timer invalidate];
    _timer = nil;
    _connected = NO;
    _screenInFlight = NO;
    _screenPending = NO;
    _macroGeneration++;
    [_session invalidateAndCancel];
    _session = nil;
    [_cmdSession invalidateAndCancel];
    _cmdSession = nil;
    _connectButton.title = @"Connect";
    [self setStatus:@"Not connected."];
}

- (void)connectPressed:(id)sender {
    (void)sender;
    if (_connected) { [self disconnect]; return; }

    NSString *host = [_ipField.stringValue stringByTrimmingCharactersInSet:
                      [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (host.length == 0 || [host rangeOfCharacterFromSet:
        [NSCharacterSet characterSetWithCharactersInString:@"/?# @\\"]].location != NSNotFound) {
        [self setStatus:@"Enter a phone IP or hostname (no path or credentials)."];
        return;
    }
    _host = host;
    _user = _userField.stringValue;
    _pass = _passField.stringValue;
    _useHTTPS = (_httpsCheck.state == NSControlStateValueOn);
    _baseURL = [NSString stringWithFormat:@"%@://%@", _useHTTPS ? @"https" : @"http", host];
    // Sent preemptively: the phone validates these credentials against the CUCM authentication URL.
    NSData *cred = [[NSString stringWithFormat:@"%@:%@", _user, _pass ?: @""] dataUsingEncoding:NSUTF8StringEncoding];
    _authHeader = [@"Basic " stringByAppendingString:[cred base64EncodedStringWithOptions:0]];

    // Phones commonly use self-signed certificates, so HTTPS trust is relaxed for this host only.
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    // The phone checks the login against the CUCM authentication URL, which can be slow.
    cfg.timeoutIntervalForRequest = 40;
    cfg.timeoutIntervalForResource = 60;
    cfg.HTTPMaximumConnectionsPerHost = 1;
    _session = [NSURLSession sessionWithConfiguration:cfg delegate:self delegateQueue:nil];
    // Commands use their own connection so a slow screenshot download never delays a key press.
    NSURLSessionConfiguration *ccfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    ccfg.timeoutIntervalForRequest = 20;
    _cmdSession = [NSURLSession sessionWithConfiguration:ccfg delegate:self delegateQueue:nil];

    ccPhoneKeychainSet(ccPhoneKeychainAccount(_user, _host),
                       _rememberCheck.state == NSControlStateValueOn ? _pass : @"");
    [self saveConfig];

    _connected = YES;
    _connectButton.title = @"Disconnect";
    [self setStatus:[NSString stringWithFormat:@"Connecting to %@ ...", host]];
    [self refreshScreen];
    _timer = [NSTimer scheduledTimerWithTimeInterval:6 target:self
                                            selector:@selector(refreshScreen) userInfo:nil repeats:YES];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
didReceiveChallenge:(NSURLAuthenticationChallenge *)ch
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))done {
    (void)session; (void)task;
    [self handleChallenge:ch completion:done];
}

- (void)URLSession:(NSURLSession *)session didReceiveChallenge:(NSURLAuthenticationChallenge *)ch
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))done {
    (void)session;
    [self handleChallenge:ch completion:done];
}

- (NSString *)authFailureText:(NSInteger)code resp:(NSURLResponse *)resp data:(NSData *)data {
    NSString *hdr = [resp isKindOfClass:[NSHTTPURLResponse class]]
        ? [(NSHTTPURLResponse *)resp allHeaderFields][@"WWW-Authenticate"] : nil;
    NSString *body = data.length
        ? [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(0, MIN(data.length, (NSUInteger)160))]
                                encoding:NSUTF8StringEncoding] : nil;
    body = [[body stringByReplacingOccurrencesOfString:@"\n" withString:@" "]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSMutableString *s = [NSMutableString stringWithFormat:
        @"HTTP %ld: phone refused the login (check user, password, Controlled Devices, and that this IP is that phone).",
        (long)code];
    if (hdr.length)  [s appendFormat:@" WWW-Authenticate: %@.", hdr];
    if (body.length) [s appendFormat:@" Reply: %@", body];
    return s;
}

- (void)handleChallenge:(NSURLAuthenticationChallenge *)ch
             completion:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))done {
    NSURLProtectionSpace *ps = ch.protectionSpace;
    if ([ps.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] &&
        [ps.host isEqualToString:_host] && ps.serverTrust) {
        done(NSURLSessionAuthChallengeUseCredential, [NSURLCredential credentialForTrust:ps.serverTrust]);
    } else if (([ps.authenticationMethod isEqualToString:NSURLAuthenticationMethodHTTPBasic] ||
                [ps.authenticationMethod isEqualToString:NSURLAuthenticationMethodDefault]) &&
               [ps.host isEqualToString:_host] && _user.length && ch.previousFailureCount == 0) {
        done(NSURLSessionAuthChallengeUseCredential,
             [NSURLCredential credentialWithUser:_user password:_pass ?: @""
                                     persistence:NSURLCredentialPersistenceNone]);
    } else {
        done(NSURLSessionAuthChallengePerformDefaultHandling, nil);
    }
}

- (void)refreshPressed:(id)sender { (void)sender; if (_connected) [self refreshScreen]; }

- (void)refreshScreen {
    if (!_connected || !_session) return;
    if (_screenInFlight) { _screenPending = YES; return; }
    _screenInFlight = YES;
    NSDate *started = [NSDate date];
    NSString *u = [NSString stringWithFormat:@"%@/CGI/Screenshot?id=%lld", _baseURL,
                   (long long)([[NSDate date] timeIntervalSince1970] * 1000)];
    NSURL *url = [NSURL URLWithString:u];
    if (!url) { _screenInFlight = NO; return; }
    NSMutableURLRequest *sreq = [NSMutableURLRequest requestWithURL:url];
    if (_authHeader) [sreq setValue:_authHeader forHTTPHeaderField:@"Authorization"];
    NSURLSessionDataTask *t = [_session dataTaskWithRequest:sreq
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        self.screenInFlight = NO;
        if (self.screenPending) {
            self.screenPending = NO;
            dispatch_async(dispatch_get_main_queue(), ^{ [self refreshScreen]; });
        }
        NSTimeInterval secs = -[started timeIntervalSinceNow];
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)resp statusCode] : 0;
        if (err) {
            [self setStatus:[NSString stringWithFormat:@"Screenshot failed after %.0fs: %@", secs, err.localizedDescription]];
            return;
        }
        if (code == 401 || code == 403) {
            [self setStatus:[self authFailureText:code resp:resp data:data]];
            return;
        }
        NSImage *img = (code == 200 && data.length) ? [[NSImage alloc] initWithData:data] : nil;
        if (!img) {
            NSString *perr = ccPhoneErrorFromBody(data);
            if (perr) { [self setStatus:perr]; return; }
            NSString *body = data.length
                ? [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(0, MIN(data.length, (NSUInteger)200))]
                                        encoding:NSUTF8StringEncoding] : nil;
            [self setStatus:[NSString stringWithFormat:@"Phone replied HTTP %ld in %.0fs without an image: %@",
                             (long)code, secs, body.length ? body : @"(empty)"]];
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.screenView.image = img;
            NSDateFormatter *f = [[NSDateFormatter alloc] init];
            f.dateFormat = @"HH:mm:ss";
            self.statusLabel.stringValue = [NSString stringWithFormat:@"Connected to %@ - updated %@",
                                            self.host, [f stringFromDate:[NSDate date]]];
        });
    }];
    [t resume];
}

- (void)setCmdStatus:(NSString *)s {
    dispatch_async(dispatch_get_main_queue(), ^{ self.cmdLabel.stringValue = s ?: @""; });
}

// `label` names the command in the "Last command" line, e.g. "Key:NavUp".
- (void)postExecute:(NSString *)xml label:(NSString *)label {
    if (!_connected || !_cmdSession) { [self setStatus:@"Connect to a phone first."]; return; }
    NSURL *url = [NSURL URLWithString:[_baseURL stringByAppendingString:@"/CGI/Execute"]];
    if (!url) return;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    // The phone expects the XML payload form-encoded.
    NSMutableCharacterSet *allowed = [[NSCharacterSet alphanumericCharacterSet] mutableCopy];
    [allowed addCharactersInString:@"-._~"];
    NSString *enc = [xml stringByAddingPercentEncodingWithAllowedCharacters:allowed];
    req.HTTPBody = [[@"XML=" stringByAppendingString:enc] dataUsingEncoding:NSUTF8StringEncoding];
    [req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    if (_authHeader) [req setValue:_authHeader forHTTPHeaderField:@"Authorization"];
    [self setCmdStatus:[NSString stringWithFormat:@"Last command: %@ ... sending", label]];
    NSDate *started = [NSDate date];
    NSURLSessionDataTask *t = [_cmdSession dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)resp statusCode] : 0;
        NSString *perr = ccPhoneErrorFromBody(data);
        NSString *body = data.length
            ? [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(0, MIN(data.length, (NSUInteger)120))]
                                    encoding:NSUTF8StringEncoding] : @"";
        body = [body stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSString *res;
        BOOL refused = NO;
        NSString *resp2 = ccPhoneResponseSummary(data, &refused);
        if (err) res = [NSString stringWithFormat:@"failed: %@", err.localizedDescription];
        else if (code == 401 || code == 403) res = [NSString stringWithFormat:@"HTTP %ld, login refused", (long)code];
        else if (perr) res = [NSString stringWithFormat:@"phone error: %@", body];
        else if (code >= 400) res = [NSString stringWithFormat:@"rejected, HTTP %ld %@", (long)code, body];
        else if (resp2) res = refused ? [NSString stringWithFormat:@"REFUSED by the phone: %@", resp2]
                                      : [NSString stringWithFormat:@"accepted: %@", resp2];
        else res = [NSString stringWithFormat:@"HTTP %ld%@", (long)code, body.length ? [@", reply: " stringByAppendingString:body] : @", empty reply (accepted)"];
        [self setCmdStatus:[NSString stringWithFormat:@"Last command: %@ - %@ (%.1fs)", label, res, -[started timeIntervalSinceNow]]];
        if (perr && code < 400) [self setStatus:perr];
        else if (code == 401 || code == 403) [self setStatus:[self authFailureText:code resp:resp data:data]];
        // Refresh after the phone has had time to redraw; later commands supersede earlier refreshes.
        dispatch_async(dispatch_get_main_queue(), ^{
            NSInteger token = ++self.refreshToken;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 900 * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{
                if (token == self.refreshToken) [self refreshScreen];
            });
        });
    }];
    [t resume];
}

- (void)postExecute:(NSString *)xml { [self postExecute:xml label:@"command"]; }

- (void)sendKey:(NSString *)key {
    if (!ccPhoneIsValidKeyName(key)) { [self setStatus:[NSString stringWithFormat:@"Invalid key name: %@", key]]; return; }
    [self postExecute:[NSString stringWithFormat:
        @"<CiscoIPPhoneExecute><ExecuteItem URL=\"Key:%@\" /></CiscoIPPhoneExecute>", key]
                label:[@"Key:" stringByAppendingString:key]];
}

- (void)keyPressed:(NSButton *)b {
    if ([b.identifier isEqualToString:@"Buzz"]) {
        [self postExecute:@"<CiscoIPPhoneExecute><ExecuteItem URL=\"Play:CallBack.raw\" /></CiscoIPPhoneExecute>"
                    label:@"Play:CallBack.raw"];
        return;
    }
    [self sendKey:b.identifier];
}

- (void)dialPressed:(id)sender {
    (void)sender;
    NSString *n = ccPhoneCleanDialString(_dialField.stringValue);
    if (n.length == 0) { [self setStatus:@"Enter a number to dial."]; return; }
    [self postExecute:[NSString stringWithFormat:
        @"<CiscoIPPhoneExecute><ExecuteItem URL=\"Dial:%@\" /></CiscoIPPhoneExecute>", n]
                label:[@"Dial:" stringByAppendingString:n]];
}

- (void)mcastPressed:(id)sender {
    (void)sender;
    NSString *a = [_mcastField.stringValue stringByTrimmingCharactersInSet:
                   [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    // Multicast address, optionally with :port (digits, dots and a colon only).
    NSCharacterSet *bad = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789.:"] invertedSet];
    if (a.length == 0 || [a rangeOfCharacterFromSet:bad].location != NSNotFound) {
        [self setStatus:@"Enter a multicast address like 239.1.1.13:20480."];
        return;
    }
    [self postExecute:[NSString stringWithFormat:
        @"<CiscoIPPhoneExecute><ExecuteItem URL=\"RTPMRx:%@:100\" /></CiscoIPPhoneExecute>", a]
                label:[@"RTPMRx:" stringByAppendingString:a]];
}

- (void)mcastStopPressed:(id)sender {
    (void)sender;
    [self postExecute:@"<CiscoIPPhoneExecute><ExecuteItem URL=\"RTPMRx:Stop\" /></CiscoIPPhoneExecute>"
                label:@"RTPMRx:Stop"];
}

- (void)textPressed:(id)sender {
    (void)sender;
    NSString *m = _textField.stringValue;
    if (m.length == 0) return;
    [self postExecute:[NSString stringWithFormat:
        @"<CiscoIPPhoneText><Title>Informational Message</Title><Prompt></Prompt><Text>%@</Text></CiscoIPPhoneText>",
        ccPhoneXmlEscape(m)]
                label:@"Show text"];
}

- (void)macroPressed:(id)sender {
    (void)sender;
    NSMutableArray<NSString *> *steps = [NSMutableArray array];
    for (NSString *s in [_macroField.stringValue componentsSeparatedByString:@","]) {
        NSString *t = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (t.length) [steps addObject:t];
    }
    if (steps.count == 0) return;
    if (steps.count > 60) { [self setStatus:@"Macro too long (max 60 steps)."]; return; }
    for (NSString *s in steps) {
        if (![s isEqualToString:@"Pause"] && !ccPhoneIsValidKeyName(s)) {
            [self setStatus:[NSString stringWithFormat:@"Invalid macro step: %@", s]];
            return;
        }
    }
    NSInteger gen = ++_macroGeneration;
    [self runMacro:steps index:0 generation:gen];
}

- (void)runMacro:(NSArray<NSString *> *)steps index:(NSUInteger)i generation:(NSInteger)gen {
    if (gen != _macroGeneration || !_connected || i >= steps.count) return;
    if (![steps[i] isEqualToString:@"Pause"]) [self sendKey:steps[i]];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        [self runMacro:steps index:i + 1 generation:gen];
    });
}
@end

static CCPhoneController *gPhone = nil;
static void cmd_phoneControl() {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gPhone) gPhone = [[CCPhoneController alloc] init];
        [gPhone toggle];
    });
}

// Plugin-menu commands
static void cmd_showPanel() { showPanel(); }

static void cmd_installCiscoUdlLanguage() {
    @autoreleasepool {
        NSString *dir = ccNextpadUserDefineLangDir();
        if (!dir) {
            ccShowInfoAlert(@"CiscoCollab Language",
                            @"Could not resolve the userDefineLangs directory.");
            return;
        }

        NSError *mkdirErr = nil;
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:&mkdirErr];
        if (mkdirErr) {
            ccShowInfoAlert(@"CiscoCollab Language",
                            [NSString stringWithFormat:@"Could not create %@\n%@",
                             dir, mkdirErr.localizedDescription ?: @"unknown error"]);
            return;
        }

        NSString *path = [dir stringByAppendingPathComponent:@"CiscoCollab.xml"];
        NSError *writeErr = nil;
        BOOL ok = [ccCiscoUdlXml() writeToFile:path
                                     atomically:YES
                                       encoding:NSUTF8StringEncoding
                                          error:&writeErr];
        if (!ok || writeErr) {
            ccShowInfoAlert(@"CiscoCollab Language",
                            [NSString stringWithFormat:@"Could not write %@\n%@",
                             path, writeErr.localizedDescription ?: @"unknown error"]);
            return;
        }

        NSString *msg = [NSString stringWithFormat:
            @"CiscoCollab language installed/updated at:\n%@\n\n"
             "Now choose Language -> CiscoCollab in Nextpad++.\n\n"
             "If it does not appear, restart Nextpad++.", path];
        ccShowInfoAlert(@"CiscoCollab Language", msg);
    }
}

static void cmd_toggleCiscoColoring() {
    gCiscoNativeLanguageEnabled = false;
    ccClearNativeLanguageFromCurrentDocument();
}

static void cmd_extractArchive() {
    dispatch_async(dispatch_get_main_queue(), ^{ [ccEnsurePanel() actionExtractNested:nil]; });
}

// Plugin exports
static const int NB_FUNC = 5;
static FuncItem  g_funcItem[NB_FUNC];
static ShortcutKey g_sk[2];
static int gFuncIdx = 0;

static void addItem(const char *name, PFUNCPLUGINCMD fn,
                    ShortcutKey *sk = nullptr) {
    if (gFuncIdx >= NB_FUNC) return;
    strlcpy(g_funcItem[gFuncIdx]._itemName, name, NPP_MENU_ITEM_SIZE);
    g_funcItem[gFuncIdx]._pFunc      = fn;
    g_funcItem[gFuncIdx]._cmdID      = 0;
    g_funcItem[gFuncIdx]._init2Check = false;
    g_funcItem[gFuncIdx]._pShKey     = sk;
    gFuncIdx++;
}

// ── Toolbar buttons ──────────────────────────────────────────────────────────
// Icons are drawn from SF Symbols into the plugin folder on first run (name.png and
// name_dark.png). Existing files are never overwritten, so you can replace them.
static NSString *ccPluginDir() {
    Dl_info info;
    if (dladdr((const void *)&ccPluginDir, &info) && info.dli_fname)
        return [[NSString stringWithUTF8String:info.dli_fname] stringByDeletingLastPathComponent];
    return nil;
}

static void ccWriteToolbarIcon(NSString *path, NSString *symbol, bool dark) {
    if ([[NSFileManager defaultManager] fileExistsAtPath:path]) return;
    if (@available(macOS 11.0, *)) {
        NSImage *sym = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];
        if (!sym) return;
        const NSInteger px = 64;
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
            initWithBitmapDataPlanes:NULL pixelsWide:px pixelsHigh:px bitsPerSample:8 samplesPerPixel:4
                            hasAlpha:YES isPlanar:NO colorSpaceName:NSCalibratedRGBColorSpace
                         bytesPerRow:0 bitsPerPixel:0];
        rep.size = NSMakeSize(px, px);   // 1 point = 1 pixel, so drawing coordinates match the bitmap
        NSGraphicsContext *ctx = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
        [NSGraphicsContext saveGraphicsState];
        [NSGraphicsContext setCurrentContext:ctx];
        [[NSColor clearColor] set];
        NSRectFill(NSMakeRect(0, 0, px, px));
        // Fit the symbol into a 48x48 box, keeping its aspect ratio.
        NSSize s = sym.size;
        CGFloat k = MIN(48.0 / MAX(s.width, 1), 48.0 / MAX(s.height, 1));
        NSRect r = NSMakeRect((px - s.width * k) / 2, (px - s.height * k) / 2, s.width * k, s.height * k);
        [sym drawInRect:r fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
        [(dark ? [NSColor colorWithCalibratedWhite:0.92 alpha:1.0]
               : [NSColor colorWithCalibratedWhite:0.22 alpha:1.0]) set];
        NSRectFillUsingOperation(NSMakeRect(0, 0, px, px), NSCompositingOperationSourceIn);
        [NSGraphicsContext restoreGraphicsState];
        NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        if (png) [png writeToFile:path atomically:YES];
    }
}

static bool gToolbarRegistered = false;

// Registers one toolbar button per menu command: message 2125, wParam = cmdID, lParam = "name.png".
static void ccRegisterToolbarIcons() {
    if (gToolbarRegistered) return;
    NSString *dir = ccPluginDir();
    if (!dir) return;
    // The host fills in each FuncItem's _cmdID after reading the menu array; wait until it has.
    bool haveIds = false;
    for (int i = 0; i < NB_FUNC; i++) if (g_funcItem[i]._cmdID != 0) haveIds = true;
    if (!haveIds) return;

    struct Btn { int index; const char *file; const char *dark; NSString *symbol; };
    const Btn buttons[] = {
        {0, "shl_panel.png",   "shl_panel_dark.png",   @"sidebar.right"},
        {1, "shl_phone.png",   "shl_phone_dark.png",   @"phone"},
        {2, "shl_extract.png", "shl_extract_dark.png", @"archivebox"},
    };
    for (const Btn &b : buttons) {
        int cmdID = g_funcItem[b.index]._cmdID;
        if (cmdID == 0) continue;
        ccWriteToolbarIcon([dir stringByAppendingPathComponent:@(b.file)], b.symbol, false);
        ccWriteToolbarIcon([dir stringByAppendingPathComponent:@(b.dark)], b.symbol, true);
        g_nppData._sendMessage(g_nppData._nppHandle, NPPM_ADDTOOLBARICON_FORDARKMODE,
                               (uintptr_t)cmdID, (intptr_t)b.file);
    }
    gToolbarRegistered = true;
}

extern "C" NPP_EXPORT void setInfo(NppData data) {
    g_nppData = data;

    char buf[4096] = {};
    g_nppData._sendMessage(g_nppData._nppHandle,
                           NPPM_GETPLUGINSCONFIGDIR,
                           sizeof(buf), (intptr_t)buf);
    std::string configDir = buf;
    if (configDir.empty() || configDir[0] != '/') {
        // Only reached if the host doesn't answer NPPM_GETPLUGINSCONFIGDIR. This
        // used to name ~/.notepad++/plugins/Config — a pre-rebrand path the host
        // abandoned, so writing here silently re-created a dead directory.
        const char *home = getenv("HOME");
        configDir = home
            ? std::string(home) + "/Library/Application Support/Nextpad++/plugins/Config"
            : ".";
    }

    @autoreleasepool {
        NSString *dir = [[NSString stringWithUTF8String:configDir.c_str()]
                         stringByStandardizingPath];
        [[NSFileManager defaultManager]
            createDirectoryAtPath:dir
          withIntermediateDirectories:YES
                         attributes:nil
                              error:nil];
    }
    g_configPath = configDir + "/SmartHighlight_highlights.json";
    gGlobalPath = g_configPath;

    // One-time migration: builds before 1.0.9 asked the host for the config folder with a wrong
    // message ID, fell back to ~/.notepad++/plugins/Config and saved there. Copy those files into
    // the real folder, never overwriting anything that already exists.
    @autoreleasepool {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *legacy = [NSHomeDirectory() stringByAppendingPathComponent:@".notepad++/plugins/Config"];
        NSString *dest = [NSString stringWithUTF8String:configDir.c_str()];
        if (![legacy isEqualToString:dest] && [fm fileExistsAtPath:legacy]) {
            for (NSString *name in @[@"SmartHighlight_highlights.json", @"SmartHighlight_scopes.json",
                                     @"SmartHighlight_settings.json", @"SmartHighlight_palette.json",
                                     @"SmartHighlight_phone.json"]) {
                NSString *from = [legacy stringByAppendingPathComponent:name];
                NSString *to = [dest stringByAppendingPathComponent:name];
                if ([fm fileExistsAtPath:from] && ![fm fileExistsAtPath:to])
                    [fm copyItemAtPath:from toPath:to error:nil];
            }
            NSString *fromP = [legacy stringByAppendingPathComponent:@"SmartHighlight_presets"];
            NSString *toP = [dest stringByAppendingPathComponent:@"SmartHighlight_presets"];
            if ([fm fileExistsAtPath:fromP] && ![fm fileExistsAtPath:toP])
                [fm copyItemAtPath:fromP toPath:toP error:nil];
        }
    }

    loadHighlights();
    loadSettings();

    gFuncIdx = 0;
    // Cmd+Ctrl shortcuts; check for clashes with host/user bindings.
    g_sk[0] = {true, false, false, true, (unsigned char)'H'};
    addItem("Toggle SmartHighlight Panel",  cmd_showPanel, &g_sk[0]);
    addItem("Phone Control (prototype)...", cmd_phoneControl, nullptr);
    addItem("Extract Archive...",           cmd_extractArchive, nullptr);
    g_sk[1] = {true, false, false, true, (unsigned char)'C'};
    addItem("Clear Cisco Overlay", cmd_toggleCiscoColoring, &g_sk[1]);
    addItem("Install/Update Cisco Language (UDL)", cmd_installCiscoUdlLanguage, nullptr);
}

extern "C" NPP_EXPORT const char *getName() {
    static const char *kName = "SmartHighlight";
    return kName;
}

extern "C" NPP_EXPORT FuncItem *getFuncsArray(int *nbF) {
    *nbF = NB_FUNC;
    return g_funcItem;
}

extern "C" NPP_EXPORT void beNotified(SCNotification *notif) {
    switch (notif->nmhdr.code) {
        case NPPN_TBMODIFICATION:
            ccRegisterToolbarIcons();
            break;
        case NPPN_READY:
            ccRegisterToolbarIcons();   // no-op if already registered on TBMODIFICATION
            loadPalette();   // Load user-customized colors before setting up indicators
            setupIndicators(g_nppData._scintillaMainHandle);
            setupIndicators(g_nppData._scintillaSecondHandle);
            // Clear any leftover Cisco indicators from previous sessions
            for (int i = 0; i < CC_NUM_STYLES; i++) {
                clearIndicator(g_nppData._scintillaMainHandle,   CC_IND_BASE + i);
                clearIndicator(g_nppData._scintillaSecondHandle, CC_IND_BASE + i);
            }
            requestDeferredApply(12);
            sci(g_nppData._scintillaMainHandle,   SCI_SETMOUSEDWELLTIME, 450);
            sci(g_nppData._scintillaSecondHandle, SCI_SETMOUSEDWELLTIME, 450);
            dispatch_async(dispatch_get_main_queue(), ^{ ccInstallContextMenuMonitor(); });
            // NOTE: Do NOT call showPanel() here - it can cause startup crashes.
            // Panel is shown only via manual menu trigger (cmd_showPanel).
            break;
        case NPPN_BUFFERACTIVATED:
        case NPPN_FILEOPENED:
            requestDeferredApply(6);
            gLastParsedHandle = 0;
            gLastParsedLineStart = -1;
            gLastParsedLineText.clear();
            gLastCaretHandle = 0;
            gLastCaretLineNum = -1;
            for (int i = 0; i < CC_NUM_STYLES; i++)
                clearIndicator(curScintilla(), CC_IND_BASE + i);
            {
                uintptr_t bufId = (uintptr_t)notif->nmhdr.idFrom;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC),
                               dispatch_get_main_queue(), ^{
                    ccMaybeHintCiscoLanguage(curScintilla(), bufId);
                });
            }
            break;
        case NPPN_FILECLOSED:
            gLangHintedBuffers.erase((uintptr_t)notif->nmhdr.idFrom);
            break;
        case SCN_DWELLSTART:
            ccHandleDwellStart(curScintilla(), notif->position);
            break;
        case SCN_DWELLEND:
            if (gCallTipsEnabled) sci(curScintilla(), SCI_CALLTIPCANCEL);
            break;
        case SCN_UPDATEUI:
            if (notif->updated & SC_UPDATE_V_SCROLL)
                ccMaybeRefreshForScroll(curScintilla());
            if (gPanel) {
                NppHandle h = curScintilla();
                if (h) {
                    intptr_t caretPos = sci(h, SCI_GETCURRENTPOS, 0, 0);
                    if (caretPos >= 0) {
                        intptr_t lineNum = sci(h, SCI_LINEFROMPOSITION, (uintptr_t)caretPos, 0);
                        if (gLastCaretHandle != (uintptr_t)h || gLastCaretLineNum != lineNum) {
                            gLastCaretHandle = (uintptr_t)h;
                            gLastCaretLineNum = lineNum;
                            // Reset parse dedupe so auto-parse runs fresh on each new line.
                            gLastParsedHandle = 0;
                            gLastParsedLineStart = -1;
                            gLastParsedLineText.clear();
                            [gPanel autoParseRelevantAtPosition:caretPos inHandle:h];
                        }
                    }
                }
            }
            break;
        case NPPN_SHUTDOWN:
            if (gDockPanelHandle) {
                g_nppData._sendMessage(
                    g_nppData._nppHandle,
                    NPPM_DMM_UNREGISTERPANEL,
                    (uintptr_t)gDockPanelHandle,
                    0);
                gDockPanelHandle = nullptr;
                gDockPanelVisible = false;
            }
            break;
        default:
            break;
    }
}

extern "C" NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) {
    return 1;
}
