// TidyText — macOS port of the Windows Notepad++ plugin (GPL-2).
// Highlights and repairs non-printing and mis-encoded text: NBSP, soft hyphen,
// zero-width chars, BOM, line/paragraph separators, stray C0/C1 controls,
// chopped-high-byte typography (0x19 → ’), and full UTF-8-read-as-Latin-1
// mojibake runs. Plus "send selection to ChatGPT/Claude/Gemini" and a
// contextMenu.xml installer for right-click access.
//
// Port notes vs. the Windows source:
//  * Scan/repair/jump logic (NonPrintingChars.cpp) ports verbatim — buffers
//    are UTF-8 on both platforms, which is the detector's whole premise.
//  * SCI_GETSELTEXT returns the selection length WITHOUT the NUL in this
//    host's Scintilla 5 (Windows-era code assumed +1) — adjusted.
//  * ShellExecute → NSWorkspace openURL; clipboard → NSPasteboard;
//    MessageBox → NSAlert; "press Ctrl+V" wording → ⌘V.
//  * contextMenu.xml lives at <settings root>/contextMenu.xml here; the host
//    copies the bundled default there on first launch, and parses
//    PluginEntryName/PluginCommandItemName (MainWindowController.mm) — the
//    installer ports intact, keeping the .tidytext.bak backup behavior.
//  * NPPM_ALLOCATEINDICATOR per fleet rule (never a fixed indicator number).
//    Indicators live per document, so per-tab editor views are fine: the
//    highlight travels with the buffer.
// All messages used are old-stock — no 1.1.5-only API; works on 1.1.3+.
#import <Cocoa/Cocoa.h>
#include "Scintilla.h"
#include "NppPluginInterfaceMac.h"
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>

namespace {

NppData nppData;
FuncItem funcItem[11];

intptr_t npp(uint32_t msg, uintptr_t w, intptr_t l) {
    return nppData._sendMessage(nppData._nppHandle, msg, w, l);
}
NppHandle getCurrentScintilla() {
    int which = -1;
    npp(NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&which);
    if (which == -1) return 0;
    return which == 0 ? nppData._scintillaMainHandle : nppData._scintillaSecondHandle;
}
intptr_t sci(NppHandle h, uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return nppData._sendMessage(h, msg, w, l);
}

void tidySetStatus(NSString *text) {
    npp(NPPM_SETSTATUSBAR, STATUSBAR_DOC_TYPE, (intptr_t)text.UTF8String);
}
void alertInfo(NSString *text) {
    NSAlert *a = [[NSAlert alloc] init];
    a.alertStyle = NSAlertStyleInformational;
    a.messageText = @"TidyText";
    a.informativeText = text;
    [a runModal];
}
void alertWarn(NSString *text) {
    NSAlert *a = [[NSAlert alloc] init];
    a.alertStyle = NSAlertStyleWarning;
    a.messageText = @"TidyText";
    a.informativeText = text;
    [a runModal];
}

// ───────────────────────── non-printing / mojibake scan ─────────────────────

struct CharMatch {
    Sci_Position startByte;
    Sci_Position byteLength;
    std::string replacement;   // empty means "delete this character"
};

// Decodes one UTF-8 codepoint starting at buf[pos] (pos < len). Always
// advances by at least 1 byte, even on malformed input.
uint32_t decodeUtf8(const unsigned char *buf, size_t len, size_t pos, size_t &outLen) {
    unsigned char b0 = buf[pos];
    size_t remaining = len - pos;
    auto isCont = [buf, len](size_t i) { return i < len && (buf[i] & 0xC0) == 0x80; };
    if (b0 < 0x80) { outLen = 1; return (uint32_t)b0; }
    if ((b0 & 0xE0) == 0xC0 && remaining >= 2 && isCont(pos + 1)) {
        outLen = 2;
        return (((uint32_t)b0 & 0x1F) << 6) | ((uint32_t)buf[pos + 1] & 0x3F);
    }
    if ((b0 & 0xF0) == 0xE0 && remaining >= 3 && isCont(pos + 1) && isCont(pos + 2)) {
        outLen = 3;
        return (((uint32_t)b0 & 0x0F) << 12) |
               (((uint32_t)buf[pos + 1] & 0x3F) << 6) |
               ((uint32_t)buf[pos + 2] & 0x3F);
    }
    if ((b0 & 0xF8) == 0xF0 && remaining >= 4 && isCont(pos + 1) && isCont(pos + 2) && isCont(pos + 3)) {
        outLen = 4;
        return (((uint32_t)b0 & 0x07) << 18) |
               (((uint32_t)buf[pos + 1] & 0x3F) << 12) |
               (((uint32_t)buf[pos + 2] & 0x3F) << 6) |
               ((uint32_t)buf[pos + 3] & 0x3F);
    }
    outLen = 1;   // invalid lead byte: consume raw so scanning always progresses
    return (uint32_t)b0;
}

std::string encodeUtf8(uint32_t cp) {
    std::string out;
    if (cp <= 0x7Fu) {
        out.push_back((char)cp);
    } else if (cp <= 0x7FFu) {
        out.push_back((char)(0xC0u | (cp >> 6)));
        out.push_back((char)(0x80u | (cp & 0x3Fu)));
    } else if (cp <= 0xFFFFu) {
        out.push_back((char)(0xE0u | (cp >> 12)));
        out.push_back((char)(0x80u | ((cp >> 6) & 0x3Fu)));
        out.push_back((char)(0x80u | (cp & 0x3Fu)));
    } else {
        out.push_back((char)(0xF0u | (cp >> 18)));
        out.push_back((char)(0x80u | ((cp >> 12) & 0x3Fu)));
        out.push_back((char)(0x80u | ((cp >> 6) & 0x3Fu)));
        out.push_back((char)(0x80u | (cp & 0x3Fu)));
    }
    return out;
}

bool lookupReplacement(uint32_t cp, std::string &replacement) {
    switch (cp) {
        case 0x00A0u: replacement = " ";  return true; // no-break space
        case 0x00ADu: replacement = "";   return true; // soft hyphen
        case 0x200Bu: replacement = "";   return true; // zero width space
        case 0x200Cu: replacement = "";   return true; // zero width non-joiner
        case 0x200Du: replacement = "";   return true; // zero width joiner
        case 0xFEFFu: replacement = "";   return true; // zero width no-break space / BOM
        case 0x2028u: replacement = "\n"; return true; // line separator
        case 0x2029u: replacement = "\n"; return true; // paragraph separator
        // Typographic characters whose high byte was chopped off, leaving only
        // the low byte as a C0 control, e.g. "It<0x19>s" for "It's".
        case 0x13u: replacement = encodeUtf8(0x2013u); return true; // was en dash
        case 0x14u: replacement = encodeUtf8(0x2014u); return true; // was em dash
        case 0x18u: replacement = encodeUtf8(0x2018u); return true; // was left single quote
        case 0x19u: replacement = encodeUtf8(0x2019u); return true; // was right single quote
        case 0x1Cu: replacement = encodeUtf8(0x201Cu); return true; // was left double quote
        case 0x1Du: replacement = encodeUtf8(0x201Du); return true; // was right double quote
        default:
            if (cp <= 0x1Fu && cp != 0x09u && cp != 0x0Au && cp != 0x0Du) {
                replacement = "";   // stray C0 control char
                return true;
            }
            if (cp >= 0x80u && cp <= 0x9Fu) {
                replacement = "";   // stray C1 control char
                return true;
            }
            return false;
    }
}

void getScanRange(NppHandle h, bool wholeDocOnly, Sci_Position &start, Sci_Position &end) {
    Sci_Position selStart = (Sci_Position)sci(h, SCI_GETSELECTIONSTART);
    Sci_Position selEnd = (Sci_Position)sci(h, SCI_GETSELECTIONEND);
    if (!wholeDocOnly && selEnd > selStart) {
        start = selStart;
        end = selEnd;
    } else {
        start = 0;
        end = (Sci_Position)sci(h, SCI_GETLENGTH);
    }
}

// Mojibake repair: text that was valid UTF-8 but got reinterpreted as
// Latin-1/1252 ends up as 2-4 separate "junk" codepoints; reinterpreting their
// low bytes as a raw UTF-8 stream recovers the original character.
size_t tryMojibakeRepair(const unsigned char *buf, size_t len, size_t pos, uint32_t lead,
                         size_t leadLen, uint32_t &recoveredCp, size_t &srcBytes) {
    if (lead < 0xC2u || lead > 0xF4u) return 0;
    unsigned char synth[4];
    size_t synthSrcLen[4];
    size_t available = 0;
    size_t p = pos;
    while (p < len && available < 4) {
        size_t cl = 1;
        uint32_t cp = (available == 0) ? lead : decodeUtf8(buf, len, p, cl);
        if (available == 0) cl = leadLen;
        if (cp > 0xFFu) break;
        synth[available] = (unsigned char)cp;
        synthSrcLen[available] = cl;
        ++available;
        p += cl;
    }
    if (available < 2) return 0;
    size_t consumed = 1;
    uint32_t cp = decodeUtf8(synth, available, 0, consumed);
    if (consumed < 2) return 0;
    srcBytes = 0;
    for (size_t k = 0; k < consumed; ++k) srcBytes += synthSrcLen[k];
    recoveredCp = cp;
    return consumed;
}

bool isLetter(unsigned char c) {
    return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z');
}
bool isContractionSuffixAt(const unsigned char *buf, size_t len, size_t p) {
    if (p >= len) return false;
    size_t n = 0;
    while (p + n < len && isLetter(buf[p + n]) && n < 3) ++n;
    if (p + n < len && isLetter(buf[p + n])) return false;   // longer word
    if (n == 1) {
        unsigned char c = buf[p] | 0x20;
        return c == 's' || c == 't' || c == 'm' || c == 'd';
    }
    if (n == 2) {
        unsigned char a = buf[p] | 0x20, b = buf[p + 1] | 0x20;
        return (a == 'r' && b == 'e') || (a == 'v' && b == 'e') || (a == 'l' && b == 'l');
    }
    return false;
}
// An apostrophe damaged by encoding often leaves a stray space ("armor' s");
// absorb it so the result is "armor's".
void absorbApostropheSpace(const unsigned char *buf, size_t len, size_t pos,
                           CharMatch &m, Sci_Position base) {
    size_t end = pos + (size_t)m.byteLength;
    if (end + 1 < len && buf[end] == ' ' && isContractionSuffixAt(buf, len, end + 1)) {
        m.byteLength += 1;
    } else if (pos >= 2 && buf[pos - 1] == ' ' && isLetter(buf[pos - 2]) &&
               isContractionSuffixAt(buf, len, end)) {
        m.startByte = base + (Sci_Position)(pos - 1);
        m.byteLength += 1;
    }
}

std::vector<CharMatch> scanForMatches(NppHandle h, bool wholeDocOnly) {
    std::vector<CharMatch> matches;
    Sci_Position start = 0, end = 0;
    getScanRange(h, wholeDocOnly, start, end);
    if (end <= start) return matches;

    // A few bytes of context each side so a selection-only scan can still see
    // a neighbouring space; only matches inside [start,end) are reported.
    Sci_Position docLen = (Sci_Position)sci(h, SCI_GETLENGTH);
    Sci_Position pre = (start < 4) ? start : 4;
    Sci_Position post = (docLen - end < 4) ? (docLen - end) : 4;
    Sci_Position bufStart = start - pre;
    Sci_Position bufEnd = end + post;

    size_t len = (size_t)(bufEnd - bufStart);
    std::vector<char> buf(len + 1);
    Sci_TextRangeFull tr;
    tr.chrg.cpMin = bufStart;
    tr.chrg.cpMax = bufEnd;
    tr.lpstrText = buf.data();
    sci(h, SCI_GETTEXTRANGEFULL, 0, (intptr_t)&tr);

    const unsigned char *ubuf = (const unsigned char *)buf.data();
    size_t scanEnd = (size_t)(pre + (end - start));
    size_t pos = (size_t)pre;
    while (pos < scanEnd) {
        size_t charLen = 1;
        uint32_t cp = decodeUtf8(ubuf, len, pos, charLen);
        if (cp >= 0x20u && cp < 0x7Fu) { ++pos; continue; }   // plain ASCII fast path

        uint32_t recoveredCp = 0;
        size_t srcBytes = 0;
        size_t consumed = tryMojibakeRepair(ubuf, len, pos, cp, charLen, recoveredCp, srcBytes);
        if (consumed > 0) {
            CharMatch m;
            if (!lookupReplacement(recoveredCp, m.replacement))
                m.replacement = encodeUtf8(recoveredCp);
            m.startByte = bufStart + (Sci_Position)pos;
            m.byteLength = (Sci_Position)srcBytes;
            if (recoveredCp == 0x2019u)
                absorbApostropheSpace(ubuf, len, pos, m, bufStart);
            matches.push_back(m);
            pos += srcBytes;
            continue;
        }

        CharMatch m;
        if (lookupReplacement(cp, m.replacement)) {
            m.startByte = bufStart + (Sci_Position)pos;
            m.byteLength = (Sci_Position)charLen;
            if (cp == 0x19u || cp == 0x2019u)
                absorbApostropheSpace(ubuf, len, pos, m, bufStart);
            matches.push_back(m);
        }
        pos += charLen;
    }
    return matches;
}

int g_indicatorID = -1;

int getIndicator(NppHandle h) {
    if (g_indicatorID < 0) {
        int startNumber = -1;
        npp(NPPM_ALLOCATEINDICATOR, 1, (intptr_t)&startNumber);
        g_indicatorID = startNumber;
    }
    if (g_indicatorID >= 0) {
        // (Re)applied on every use: indicator STYLE is per view here, and
        // views are per tab (src/NppScintillaIDs.h rule).
        sci(h, SCI_INDICSETSTYLE, (uintptr_t)g_indicatorID, INDIC_SQUIGGLE);
        sci(h, SCI_INDICSETFORE, (uintptr_t)g_indicatorID, 0x0000FF);   // BGR red
    }
    return g_indicatorID;
}

void applyHighlights(NppHandle h, int indicator, const std::vector<CharMatch> &matches) {
    sci(h, SCI_SETINDICATORCURRENT, (uintptr_t)indicator);
    for (const CharMatch &m : matches)
        sci(h, SCI_INDICATORFILLRANGE, (uintptr_t)m.startByte, m.byteLength);
}

Sci_Position indValueAt(NppHandle h, int ind, Sci_Position pos) {
    return (Sci_Position)sci(h, SCI_INDICATORVALUEAT, (uintptr_t)ind, pos);
}
Sci_Position indStart(NppHandle h, int ind, Sci_Position pos) {
    return (Sci_Position)sci(h, SCI_INDICATORSTART, (uintptr_t)ind, pos);
}
Sci_Position indEnd(NppHandle h, int ind, Sci_Position pos) {
    return (Sci_Position)sci(h, SCI_INDICATOREND, (uintptr_t)ind, pos);
}
bool hasAnyHighlight(NppHandle h, int ind, Sci_Position len) {
    if (len <= 0) return false;
    if (indValueAt(h, ind, 0) != 0) return true;
    return indEnd(h, ind, 0) < len;
}

bool findNextRange(NppHandle h, int ind, Sci_Position len, Sci_Position from,
                   bool includeAtStart, Sci_Position &s, Sci_Position &e) {
    Sci_Position p = from;
    if (p >= len) return false;
    if (indValueAt(h, ind, p) != 0) {
        Sci_Position rs = indStart(h, ind, p);
        if (includeAtStart && p == rs) {
            s = rs;
            e = indEnd(h, ind, rs);
            return true;
        }
        p = indEnd(h, ind, p);
        if (p >= len) return false;
    }
    Sci_Position start = indEnd(h, ind, p);   // end of the gap = start of next range
    if (start >= len || indValueAt(h, ind, start) == 0) return false;
    s = start;
    e = indEnd(h, ind, start);
    return true;
}

bool findPrevRange(NppHandle h, int ind, Sci_Position len, Sci_Position from,
                   Sci_Position &s, Sci_Position &e) {
    Sci_Position r = (from > len) ? len : from;
    if (r <= 0) return false;
    if (indValueAt(h, ind, r) != 0) r = indStart(h, ind, r);
    if (r <= 0) return false;
    Sci_Position t = r - 1;
    if (indValueAt(h, ind, t) != 0) {
        s = indStart(h, ind, t);
        e = indEnd(h, ind, t);
        return true;
    }
    Sci_Position z = indStart(h, ind, t);   // start of the gap before r
    if (z <= 0) return false;
    s = indStart(h, ind, z - 1);
    e = z;
    return true;
}

void selectRange(NppHandle h, Sci_Position s, Sci_Position e) {
    sci(h, SCI_SETSEL, (uintptr_t)s, e);
    Sci_Position line = (Sci_Position)sci(h, SCI_LINEFROMPOSITION, (uintptr_t)s);
    sci(h, SCI_ENSUREVISIBLEENFORCEPOLICY, (uintptr_t)line);
    sci(h, SCI_SCROLLCARET);
    tidySetStatus([NSString stringWithFormat:@"TidyText: match on line %ld", (long)(line + 1)]);
}

void jumpToMatch(bool forward) {
    NppHandle h = getCurrentScintilla();
    if (!h) return;
    int ind = getIndicator(h);
    if (ind < 0) return;
    Sci_Position len = (Sci_Position)sci(h, SCI_GETLENGTH);

    if (!hasAnyHighlight(h, ind, len)) {
        // Nothing highlighted yet: scan the whole document so Next/Previous
        // work without a separate step.
        std::vector<CharMatch> matches = scanForMatches(h, true);
        if (matches.empty()) {
            tidySetStatus(@"TidyText: no non-printing or mis-encoded characters found");
            return;
        }
        applyHighlights(h, ind, matches);
    }

    Sci_Position selStart = (Sci_Position)sci(h, SCI_GETSELECTIONSTART);
    Sci_Position selEnd = (Sci_Position)sci(h, SCI_GETSELECTIONEND);
    Sci_Position s = 0, e = 0;
    if (forward) {
        if (findNextRange(h, ind, len, selEnd, selEnd == selStart, s, e)) {
            selectRange(h, s, e);
        } else if (findNextRange(h, ind, len, 0, true, s, e)) {
            selectRange(h, s, e);
            tidySetStatus(@"TidyText: reached the end, wrapped to the first match");
        }
    } else {
        if (findPrevRange(h, ind, len, selStart, s, e)) {
            selectRange(h, s, e);
        } else if (findPrevRange(h, ind, len, len, s, e)) {
            selectRange(h, s, e);
            tidySetStatus(@"TidyText: reached the start, wrapped to the last match");
        }
    }
}

void highlightNonPrintingChars() {
    NppHandle h = getCurrentScintilla();
    if (!h) return;
    int indicator = getIndicator(h);
    if (indicator < 0) return;
    std::vector<CharMatch> matches = scanForMatches(h, false);
    applyHighlights(h, indicator, matches);
    alertInfo([NSString stringWithFormat:
        @"Found and highlighted %zu non-printing/mis-encoded character(s).\n\n"
        @"Use Plugins ▸ TidyText ▸ Next / Previous Match to step through them.",
        matches.size()]);
}

void nextNonPrintingChar() { jumpToMatch(true); }
void prevNonPrintingChar() { jumpToMatch(false); }

void clearNonPrintingHighlights() {
    NppHandle h = getCurrentScintilla();
    if (!h) return;
    int indicator = getIndicator(h);
    if (indicator < 0) return;
    Sci_Position len = (Sci_Position)sci(h, SCI_GETLENGTH);
    sci(h, SCI_SETINDICATORCURRENT, (uintptr_t)indicator);
    sci(h, SCI_INDICATORCLEARRANGE, 0, len);
}

void replaceNonPrintingChars() {
    NppHandle h = getCurrentScintilla();
    if (!h) return;
    std::vector<CharMatch> matches = scanForMatches(h, false);
    if (matches.empty()) {
        alertInfo(@"No non-printing or mis-encoded characters found.");
        return;
    }
    // One undo step for the whole batch; back-to-front so earlier byte
    // offsets stay valid as replacement lengths differ.
    sci(h, SCI_BEGINUNDOACTION);
    for (auto it = matches.rbegin(); it != matches.rend(); ++it) {
        sci(h, SCI_SETTARGETRANGE, (uintptr_t)it->startByte, it->startByte + it->byteLength);
        sci(h, SCI_REPLACETARGET, it->replacement.size(), (intptr_t)it->replacement.c_str());
    }
    sci(h, SCI_ENDUNDOACTION);
    alertInfo([NSString stringWithFormat:
        @"Replaced %zu non-printing/mis-encoded character(s).", matches.size()]);
}

// ───────────────────────── send selection to an AI chat ─────────────────────

// Links much beyond ~2000 characters are unreliable across browsers/sites, so
// longer selections fall back to the clipboard (upstream limit kept).
const size_t kMaxUrlChars = 2000;

void copyToClipboard(const std::string &utf8) {
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString:([NSString stringWithUTF8String:utf8.c_str()] ?: @"") forType:NSPasteboardTypeString];
}
std::string urlEncode(const std::string &utf8) {
    static const char hex[] = "0123456789ABCDEF";
    std::string out;
    out.reserve(utf8.size() * 3);
    for (unsigned char c : utf8) {
        bool unreserved = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                          (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' || c == '~';
        if (unreserved) {
            out.push_back((char)c);
        } else {
            out.push_back('%');
            out.push_back(hex[(c >> 4) & 0x0F]);
            out.push_back(hex[c & 0x0F]);
        }
    }
    return out;
}
bool openUrl(const std::string &url) {
    NSURL *u = [NSURL URLWithString:([NSString stringWithUTF8String:url.c_str()] ?: @"")];
    return u && [[NSWorkspace sharedWorkspace] openURL:u];
}

// Always copies the selection to the clipboard. If promptUrlPrefix is given
// and the text fits, opens the chat with the text already in the prompt box.
void sendSelection(const char *baseUrl, const char *promptUrlPrefix) {
    NppHandle h = getCurrentScintilla();
    if (!h) return;
    // Scintilla 5: SCI_GETSELTEXT returns the selection length WITHOUT NUL.
    intptr_t len = sci(h, SCI_GETSELTEXT, 0, 0);
    if (len <= 0) {
        alertInfo(@"No text selected.");
        return;
    }
    std::string utf8((size_t)len + 1, '\0');
    sci(h, SCI_GETSELTEXT, 0, (intptr_t)utf8.data());
    utf8.resize((size_t)len);
    copyToClipboard(utf8);

    if (promptUrlPrefix) {
        std::string url = std::string(promptUrlPrefix) + urlEncode(utf8);
        if (url.size() <= kMaxUrlChars) {
            if (openUrl(url))
                tidySetStatus(@"TidyText: opened the chat with your text (also copied to the clipboard)");
            else
                tidySetStatus(@"TidyText: could not open the browser");
            return;
        }
        openUrl(baseUrl);
        tidySetStatus(@"TidyText: selection too long to put in the link — it is on the clipboard, press ⌘V in the chat");
        return;
    }
    openUrl(baseUrl);
    tidySetStatus(@"TidyText: selection copied — press ⌘V in the chat box");
}

void sendSelectionToChatGPT() { sendSelection("https://chatgpt.com/", "https://chatgpt.com/?q="); }
void sendSelectionToClaude() { sendSelection("https://claude.ai/new", "https://claude.ai/new?q="); }
// Gemini has no supported way to pre-fill a prompt from a link.
void sendSelectionToGemini() { sendSelection("https://gemini.google.com/app", nullptr); }

// ───────────────────── contextMenu.xml right-click installer ─────────────────

const char *kEntryNames[] = {
    "Highlight Non-Printing Characters",
    "Clear Highlights",
    "Replace Non-Printing Characters",
    "Next Match",
    "Previous Match",
    "Send Selection to ChatGPT",
    "Send Selection to Claude",
    "Send Selection to Gemini",
};

// Removes every line that mentions the TidyText plugin entry or our marker.
std::string removeOldEntries(const std::string &xml) {
    std::string out;
    size_t pos = 0;
    while (pos < xml.size()) {
        size_t nl = xml.find('\n', pos);
        size_t end = (nl == std::string::npos) ? xml.size() : nl + 1;
        std::string line = xml.substr(pos, end - pos);
        if (line.find("PluginEntryName=\"TidyText\"") == std::string::npos &&
            line.find("TidyText plugin commands") == std::string::npos)
            out += line;
        pos = end;
    }
    return out;
}

void installContextMenuEntries() {
    // <settings root>/contextMenu.xml — two levels above plugins/Config, the
    // same derivation as Windows. The host copies the bundled default there on
    // first launch, so the user copy normally exists already.
    char cfg[2048] = {};
    npp(NPPM_GETPLUGINSCONFIGDIR, sizeof(cfg), (intptr_t)cfg);
    if (!cfg[0]) return;
    NSString *root = [[@(cfg) stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
    NSString *target = [root stringByAppendingPathComponent:@"contextMenu.xml"];

    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:target]) {
        alertWarn(@"Could not find contextMenu.xml (it is created on the first app launch).");
        return;
    }
    NSData *data = [NSData dataWithContentsOfFile:target];
    if (!data) {
        alertWarn(@"Could not read contextMenu.xml.");
        return;
    }
    std::string xml((const char *)data.bytes, (size_t)data.length);
    const char *closeTag = "</ScintillaContextMenu>";
    if (xml.find(closeTag) == std::string::npos) {
        alertWarn(@"contextMenu.xml has no <ScintillaContextMenu> section; left it unchanged.");
        return;
    }

    // Backup (never deletes or overwrites user data destructively).
    [fm removeItemAtPath:[target stringByAppendingString:@".tidytext.bak"] error:nil];
    [fm copyItemAtPath:target toPath:[target stringByAppendingString:@".tidytext.bak"] error:nil];

    xml = removeOldEntries(xml);
    const char *eol = (xml.find("\r\n") != std::string::npos) ? "\r\n" : "\n";

    std::string block = std::string("        <!-- TidyText plugin commands -->") + eol;
    for (const char *name : kEntryNames)
        block += std::string("        <Item FolderName=\"TidyText\" PluginEntryName=\"TidyText\" PluginCommandItemName=\"") +
                 name + "\" />" + eol;

    // After the last existing plugin entry; else before the closing tag.
    size_t insertAt = std::string::npos;
    size_t last = xml.rfind("PluginEntryName=");
    if (last != std::string::npos) {
        size_t nl = xml.find('\n', last);
        if (nl != std::string::npos) insertAt = nl + 1;
    }
    if (insertAt == std::string::npos) {
        size_t close = xml.find(closeTag);
        size_t nl = xml.rfind('\n', close);
        insertAt = (nl == std::string::npos) ? close : nl + 1;
    }
    xml.insert(insertAt, block);

    NSData *out = [NSData dataWithBytes:xml.data() length:xml.size()];
    if (![out writeToFile:target atomically:YES]) {
        alertWarn(@"Could not write contextMenu.xml (is it read-only?).");
        return;
    }
    alertInfo(@"TidyText entries were added to the right-click menu.\n\n"
              @"Restart Nextpad++ to see them. A backup of the previous file was saved as contextMenu.xml.tidytext.bak.");
}

void setCommand(size_t index, const char *name, PFUNCPLUGINCMD pFunc, ShortcutKey *sk) {
    strncpy(funcItem[index]._itemName, name, sizeof(funcItem[index]._itemName) - 1);
    funcItem[index]._pFunc = pFunc;
    funcItem[index]._init2Check = false;
    funcItem[index]._pShKey = sk;
}

} // namespace

NPP_EXPORT void setInfo(struct NppData data) {
    nppData = data;
    setCommand(0, "Highlight Non-Printing Characters", highlightNonPrintingChars, nullptr);
    setCommand(1, "Clear Highlights", clearNonPrintingHighlights, nullptr);
    setCommand(2, "Replace Non-Printing Characters", replaceNonPrintingChars, nullptr);

    // Default shortcuts: Windows uses Alt+F7 / Alt+Shift+F7, but this host
    // applies plugin chords only when they carry Cmd or Ctrl (menu-only
    // otherwise), so the mac defaults are ⌘⌥F7 / ⌘⌥⇧F7. Users can remap in
    // the Shortcut Mapper. Fields: _isCtrl, _isAlt, _isShift, _isCmd, _key.
    static ShortcutKey skNext = {false, true, false, true, 118};         // ⌘⌥F7
    static ShortcutKey skPrev = {false, true, true, true, 118};          // ⌘⌥⇧F7
    setCommand(3, "Next Match", nextNonPrintingChar, &skNext);
    setCommand(4, "Previous Match", prevNonPrintingChar, &skPrev);
    setCommand(5, "-", nullptr, nullptr);                                 // separator
    setCommand(6, "Send Selection to ChatGPT", sendSelectionToChatGPT, nullptr);
    setCommand(7, "Send Selection to Claude", sendSelectionToClaude, nullptr);
    setCommand(8, "Send Selection to Gemini", sendSelectionToGemini, nullptr);
    setCommand(9, "-", nullptr, nullptr);                                 // separator
    setCommand(10, "Add TidyText to Right-Click Menu", installContextMenuEntries, nullptr);
    funcItem[5]._pFunc = nullptr;
    funcItem[9]._pFunc = nullptr;
}
NPP_EXPORT const char *getName(void) { return "TidyText"; }
NPP_EXPORT struct FuncItem *getFuncsArray(int *count) {
    *count = (int)(sizeof(funcItem) / sizeof(funcItem[0]));
    return funcItem;
}
NPP_EXPORT void beNotified(SCNotification *n) { (void)n; }
NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) { return 1; }
