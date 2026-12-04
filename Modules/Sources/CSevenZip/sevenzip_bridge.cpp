// sevenzip_bridge.cpp -- C bridge between 7-zip C++ internals and Swift.
// All C++ exceptions are caught at the extern "C" boundary.

#include <sstream>
#include "StdAfx.h"

#include "include/sevenzip_bridge.h"

#include <cstdlib>
#include <cstring>
#include <string>
#include <deque>
#include <vector>
#include <set>
#include <unordered_map>
#include <sys/stat.h>
#include <unistd.h>
#include <fcntl.h>
#include <copyfile.h>
#include <sys/xattr.h>
#include <utility>
#include <cerrno>

#include "Common/MyWindows.h"
#include "Common/MyCom.h"
#include "Common/MyString.h"
#include "Common/StringConvert.h"
#include "Common/UTFConvert.h"
#include "Common/IntToString.h"
#include "Common/Wildcard.h"   // SplitPathToParts -- already-linked 7-Zip util

#include "Windows/FileDir.h"
#include "Windows/FileFind.h"
#include "Windows/FileName.h"
#include "Windows/PropVariant.h"
#include "Windows/PropVariantConv.h"

#include "7zip/Common/FileStreams.h"
#include "7zip/Common/StreamUtils.h"

#include "7zip/Archive/IArchive.h"
#include "7zip/IPassword.h"
#include "7zip/MyVersion.h"   // MY_VERSION -- tracks the vendored submodule

static const GUID IID_IInArchive_Local = {
  0x23170F69, 0x40C1, 0x278A,
  {0x00, 0x00, 0x00, 0x06, 0x00, 0x60, 0x00, 0x00}
};

// IInArchiveGetStream: archive group (6), sub 0x40
static const GUID IID_IInArchiveGetStream_Local = {
  0x23170F69, 0x40C1, 0x278A,
  {0x00, 0x00, 0x00, 0x06, 0x00, 0x40, 0x00, 0x00}
};

// IInStream: stream group (3), sub 0x03
static const GUID IID_IInStream_Local = {
  0x23170F69, 0x40C1, 0x278A,
  {0x00, 0x00, 0x00, 0x03, 0x00, 0x03, 0x00, 0x00}
};

// IArchiveGetRawProps: archive group (6), sub 0x70
static const GUID IID_IArchiveGetRawProps_Local = {
  0x23170F69, 0x40C1, 0x278A,
  {0x00, 0x00, 0x00, 0x06, 0x00, 0x70, 0x00, 0x00}
};

// --- External functions from ArchiveExports.cpp / CodecExports.cpp ---
STDAPI GetNumberOfFormats(UINT32 *numFormats);
STDAPI GetHandlerProperty2(UInt32 formatIndex, PROPID propID, PROPVARIANT *value);
STDAPI CreateArchiver(const GUID *clsid, const GUID *iid, void **outObject);

// --- Helpers ---

// Force 7-Zip's narrow<->wide string conversions to use UTF-8.
//
// 7-Zip's load-time constructor (DllExports2.cpp) sets the global
// `g_ForceToUTF8` from `IsNativeUTF8()`, which probes the C locale. In a macOS
// GUI/test process that locale is "C"/"POSIX", so the flag becomes false and
// `us2fs()` falls back to wcstombs() -- which cannot represent non-ASCII bytes
// and replaces them with '_'. macOS filesystem paths are always UTF-8, so we
// force the flag on. Shared with the write bridge.
//
// MY_UTF8_RAW_NON_UTF8_SUPPORTED (Package.swift) is what makes a stray byte come
// back as one escape, and a name that holds EE BE xx as three: without it those
// bytes are the very character the escape of xx is, and two of them are gone. It
// also has names written out with the escapes turned back into raw bytes, which
// APFS refuses, so that way stays as it is without the define.
void sz_force_utf8_paths(void) {
    g_ForceToUTF8 = true;
    g_Unicode_To_UTF8_Flags = Z7_UTF_FLAG_TO_UTF8_SURROGATE_ERROR;
}

static std::string UStringToUTF8(const UString &src) {
    AString dest;
    ConvertUnicodeToUTF8(src, dest);
    return std::string(dest.Ptr(), dest.Len());
}

static std::string PropVariantToUTF8(const NWindows::NCOM::CPropVariant &prop) {
    if (prop.vt == VT_BSTR && prop.bstrVal) {
        UString us(prop.bstrVal);
        return UStringToUTF8(us);
    }
    return "";
}

static int64_t FileTimeToUnixEpoch(const FILETIME &ft) {
    // FILETIME: 100-nanosecond intervals since 1601-01-01
    // Unix epoch: seconds since 1970-01-01
    // Difference: 11644473600 seconds
    UInt64 ticks = ((UInt64)ft.dwHighDateTime << 32) | ft.dwLowDateTime;
    if (ticks == 0) return -1;
    return (int64_t)(ticks / 10000000ULL - 11644473600ULL);
}

// --- Archive Handle ---

/// Paths that sz_set_entry_path gave entries, by entry.
using DecodedPaths = std::unordered_map<UInt32, UString>;

struct SZArchiveLevel {
    CMyComPtr<IInArchive> archive;
    CMyComPtr<IInStream> stream;  // stream this archive was opened from
    std::string format;           // name of the handler that opened it: "7z", "zip", "Split"
};

struct SZArchiveHandle {
    CMyComPtr<IInStream> fileStream;           // original file stream
    std::vector<SZArchiveLevel> levels;        // [0]=outermost, back()=innermost
    CMyComPtr<IArchiveGetRawProps> rawProps;    // cached; non-null if archive implements it
    bool isTree = false;                       // true only if kpidIsTree is set
    std::deque<std::string> storedStrings;     // deque: stable pointers on push_back
    UInt32 numItems;
    std::string password;
    bool hasPassword = false;
    /// What the innermost level was read from: the archive file, or for a
    /// nested level the entry of the level around it. Names an entry that has
    /// no path of its own, see entryPath().
    UString sourceName;
    DecodedPaths decodedPaths;

    /// Entries that are AppleDouble sidecars for some other entry in this
    /// archive, and so are metadata rather than files of their own. Kept out of
    /// the listing -- the same treatment alternate streams already get, which is
    /// where 7-Zip puts this metadata when the format carries it natively.
    std::set<UInt32> hiddenSidecars;
    /// For each visible entry, the sidecars describing it. An extraction of that
    /// entry has to take them along, or its metadata is left in the archive.
    std::unordered_map<UInt32, std::vector<UInt32>> companions;
    /// Sidecars describing a directory, keyed by that directory's path. Kept
    /// apart because a directory need not have an entry of its own: extracting
    /// anything inside it is what brings the directory into being, so anything
    /// inside it has to bring the sidecar too.
    std::unordered_map<std::string, std::vector<UInt32>> directoryCompanions;
    /// Normalized path per entry, for walking those directories back up.
    std::vector<std::string> pathByIndex;

    /// Expands `requested` with the sidecars of everything in it, and of every
    /// directory leading to it. Sorted and without duplicates, which is what
    /// IInArchive::Extract wants.
    std::vector<UInt32> withCompanions(const UInt32 *requested, UInt32 count) const {
        std::set<UInt32> all(requested, requested + count);
        for (UInt32 i = 0; i < count; i++) {
            auto found = companions.find(requested[i]);
            if (found != companions.end())
                all.insert(found->second.begin(), found->second.end());

            if (directoryCompanions.empty() || requested[i] >= pathByIndex.size())
                continue;
            std::string path = pathByIndex[requested[i]];
            for (size_t slash = path.rfind('/'); slash != std::string::npos;
                 slash = path.rfind('/')) {
                path.erase(slash);
                auto dir = directoryCompanions.find(path);
                if (dir != directoryCompanions.end())
                    all.insert(dir->second.begin(), dir->second.end());
                if (path.empty()) break;
            }
        }
        return std::vector<UInt32>(all.begin(), all.end());
    }

    const char* storeString(const std::string &s) {
        storedStrings.push_back(s);
        return storedStrings.back().c_str();
    }

    IInArchive* activeArchive() const {
        return levels.back().archive;
    }
};

// --- Volume callback for split/multi-volume archives ---

class COpenVolumeCallback final :
    public IArchiveOpenVolumeCallback,
    public IArchiveOpenCallback,
    public ICryptoGetTextPassword,
    public CMyUnknownImp
{
    Z7_COM_UNKNOWN_IMP_3(IArchiveOpenVolumeCallback, IArchiveOpenCallback, ICryptoGetTextPassword)

    FString _basePath;
    FString _fileName;
    std::string _password;
    bool _hasPassword = false;

public:
    /// Set when a handler asked for a password while opening. Formats that
    /// encrypt their header (7z -mhe=on, RAR -hp) cannot even be listed
    /// without one, and a failed open is otherwise indistinguishable from
    /// "not an archive".
    bool passwordRequested = false;

    void SetPassword(const char *password) {
        if (password) {
            _password = password;
            _hasPassword = true;
        } else {
            _password.clear();
            _hasPassword = false;
        }
    }

    Z7_COM7F_IMF(CryptoGetTextPassword(BSTR *password)) {
        passwordRequested = true;
        if (!_hasPassword)
            return E_ABORT;
        AString aPassword(_password.c_str());
        UString uPassword;
        ConvertUTF8ToUnicode(aPassword, uPassword);
        *password = ::SysAllocString((const OLECHAR *)(const wchar_t *)uPassword);
        return S_OK;
    }

    void SetFilePath(const FString &path) {
        int pos = path.ReverseFind_PathSepar();
        if (pos >= 0) {
            _basePath = path.Left(pos + 1);
            _fileName = path.Ptr(pos + 1);
        } else {
            _basePath.Empty();
            _fileName = path;
        }
    }

    Z7_COM7F_IMF(GetProperty(PROPID propID, PROPVARIANT *value)) {
        if (propID == kpidName) {
            NWindows::NCOM::CPropVariant prop(fs2us(_fileName));
            prop.Detach(value);
            return S_OK;
        }
        return S_OK;
    }

    Z7_COM7F_IMF(GetStream(const wchar_t *name, IInStream **inStream)) {
        *inStream = nullptr;
        UString uName(name);
        FString fName = us2fs(uName);
        FString fullPath = _basePath + fName;

        NWindows::NFile::NFind::CFileInfo fi;
        if (!fi.Find_FollowLink(fullPath) || fi.IsDir())
            return S_FALSE;

        CInFileStream *fileSpec = new CInFileStream;
        CMyComPtr<IInStream> streamRef = fileSpec;
        if (!fileSpec->Open(fullPath))
            return S_FALSE;

        *inStream = streamRef.Detach();
        return S_OK;
    }

    Z7_COM7F_IMF(SetTotal(const UInt64 *, const UInt64 *)) { return S_OK; }
    Z7_COM7F_IMF(SetCompleted(const UInt64 *, const UInt64 *)) { return S_OK; }
};

// --- Format probing helper ---

/// The callback for an archive nested inside another -- a 7z inside the "Split"
/// level of a volume set, a file system inside a disk image. It supplies the
/// password and nothing else: handed the volume callback as well, the zip
/// handler inside a volume set takes itself for a multi-volume zip and stops
/// finding its own entries. Its own flag, too: the outer open may already have
/// asked for a password while probing the raw first volume.
class CNestedOpenCallback final :
    public IArchiveOpenCallback,
    public ICryptoGetTextPassword,
    public CMyUnknownImp
{
    Z7_COM_UNKNOWN_IMP_2(IArchiveOpenCallback, ICryptoGetTextPassword)

    std::string _password;
    bool _hasPassword;

public:
    bool passwordRequested = false;

    explicit CNestedOpenCallback(const char *password)
        : _password(password ? password : ""), _hasPassword(password != nullptr) {}

    Z7_COM7F_IMF(SetTotal(const UInt64 *, const UInt64 *)) { return S_OK; }
    Z7_COM7F_IMF(SetCompleted(const UInt64 *, const UInt64 *)) { return S_OK; }

    Z7_COM7F_IMF(CryptoGetTextPassword(BSTR *password)) {
        passwordRequested = true;
        if (!_hasPassword)
            return E_ABORT;
        AString aPassword(_password.c_str());
        UString uPassword;
        ConvertUTF8ToUnicode(aPassword, uPassword);
        *password = ::SysAllocString((const OLECHAR *)(const wchar_t *)uPassword);
        return S_OK;
    }
};

/// Extracts the file extension of `sourceName`, or empty when it has none.
static UString fileExtension(const UString &sourceName) {
    const UString name = ExtractFileNameFromPath(sourceName);
    const int dot = name.ReverseFind_Dot();
    if (dot <= 0 || (unsigned)(dot + 1) >= name.Len())
        return UString();
    return UString(name.Ptr((unsigned)(dot + 1)));
}

/// Whether `extension` matches one of handler `formatIndex`'s registered
/// extension tokens (case-insensitive, whole-token match).
static bool handlerMatchesExtension(UInt32 formatIndex, const UString &extension) {
    if (extension.IsEmpty())
        return false;

    NWindows::NCOM::CPropVariant propExt;
    if (GetHandlerProperty2(formatIndex, NArchive::NHandlerPropID::kExtension, &propExt) != S_OK
        || propExt.vt != VT_BSTR || !propExt.bstrVal)
        return false;

    UStringVector tokens;
    SplitString(UString(propExt.bstrVal), tokens);
    FOR_VECTOR (k, tokens)
        if (extension.IsEqualTo_NoCase(tokens[k]))
            return true;
    return false;
}

/// Try all registered formats against the given seekable stream, each allowed
/// to look for its signature in the first `maxCheckStart` bytes.
/// Handlers flagged kByExtOnlyOpen are only tried when `sourceName` has a
/// matching registered extension.
/// Returns S_OK on success with archiveOut set, and formatOut the name 7-Zip
/// registers the format that opened it under; S_FALSE if no format matched.
static HRESULT tryOpenStream(
    IInStream *stream,
    CMyComPtr<IInArchive> &archiveOut,
    std::string &formatOut,
    IArchiveOpenCallback *callback,
    UInt64 maxCheckStart,
    const UString &sourceName)
{
    UInt32 numFormats = 0;
    GetNumberOfFormats(&numFormats);

    const UString extension = fileExtension(sourceName);

    for (UInt32 i = 0; i < numFormats; i++) {
        // Handlers flagged kByExtOnlyOpen (such as Base64) have no magic
        // header and can accept plain text; 7-Zip restricts automatic opening
        // to files whose extension matches a registered token (#430).
        NWindows::NCOM::CPropVariant propFlags;
        if (GetHandlerProperty2(i, NArchive::NHandlerPropID::kFlags, &propFlags) == S_OK
            && propFlags.vt == VT_UI4
            && (propFlags.ulVal & NArcInfoFlags::kByExtOnlyOpen) != 0
            && !handlerMatchesExtension(i, extension))
            continue;

        NWindows::NCOM::CPropVariant propClassID;
        GetHandlerProperty2(i, NArchive::NHandlerPropID::kClassID, &propClassID);
        if (propClassID.vt != VT_BSTR || !propClassID.bstrVal)
            continue;

        GUID classID;
        memcpy(&classID, propClassID.bstrVal, sizeof(GUID));

        CMyComPtr<IInArchive> archive;
        HRESULT hr = CreateArchiver(&classID, &IID_IInArchive_Local, (void **)&archive);
        if (hr != S_OK || !archive)
            continue;

        UInt64 newPos;
        stream->Seek(0, STREAM_SEEK_SET, &newPos);

        hr = archive->Open(stream, &maxCheckStart, callback);
        if (hr == S_OK) {
            archiveOut = archive;
            NWindows::NCOM::CPropVariant propName;
            GetHandlerProperty2(i, NArchive::NHandlerPropID::kName, &propName);
            formatOut = PropVariantToUTF8(propName);
            return S_OK;
        }
        archive->Close();
    }
    return S_FALSE;
}

/// Opens the given seekable stream as an archive. Returns as tryOpenStream.
///
/// An archive at the start of the stream wins. Some handlers look for their
/// signature anywhere in the first 4 MB, and asked first, the 7z handler took
/// a zip that stores a 7z for that 7z (#336). So every handler is asked about
/// the start alone before any may search, as 7-Zip's own client does. A
/// self-extracting archive opens as the program, whose handler names the
/// archive behind it as the main subfile, opened in turn by sz_open.
///
/// Shared with the write bridge, which has to open a file it changes as the
/// archive it was read as: a pending removal names entries by their number.
HRESULT sz_open_stream(
    IInStream *stream,
    CMyComPtr<IInArchive> &archiveOut,
    std::string &formatOut,
    IArchiveOpenCallback *callback,
    const UString &sourceName)
{
    // the start alone, then a search of the first 4 MB
    for (const UInt64 maxCheckStart : {(UInt64)0, (UInt64)1 << 22})
        if (tryOpenStream(stream, archiveOut, formatOut, callback, maxCheckStart, sourceName) == S_OK)
            return S_OK;
    return S_FALSE;
}

/// The path of entry `index`, or for an entry without one the name 7-Zip's own
/// client gives it: `sourceName`'s file name less its extension, so
/// `notes.txt.xz` holds `notes.txt`. bzip2, xz, lzma and compress store no
/// name and gzip only optionally; an rpm's payload is such a stream too.
static UString entryPath(IInArchive *archive, UInt32 index, const UString &sourceName,
                         const DecodedPaths &decodedPaths = {})
{
    const auto decoded = decodedPaths.find(index);
    if (decoded != decodedPaths.end())
        return decoded->second;

    NWindows::NCOM::CPropVariant prop;
    archive->GetProperty(index, kpidPath, &prop);
    if (prop.vt == VT_BSTR && prop.bstrVal && prop.bstrVal[0])
        return UString(prop.bstrVal);

    // ponytail: 7-Zip's client also gives a `tgz`, `txz`, ... back its `.tar` and
    // appends the entry's kpidExtension (GetDefaultName2, GetItem_DefaultPath).
    // A compound lists its tar, not this level; add them once a listing needs them.
    const UString name = ExtractFileNameFromPath(sourceName);
    const int dot = name.ReverseFind_Dot();
    // no extension to drop: 7-Zip's `~` keeps the entry from taking the archive's name
    UString path = dot > 0 ? name.Left((unsigned)dot) : name + L'~';
    path.TrimRight();
    return path;
}

/// The modification time an archive gives an entry.
///
/// kpidMTime is a FILETIME: 100-nanosecond ticks since 1601-01-01 UTC. An entry
/// that carries no time at all is not the same as one stamped at the epoch, so
/// `valid` keeps them apart -- a format with no time field must leave the
/// extracted file with the time it was written, not with 1601.
struct EntryTime {
    bool valid = false;
    struct timespec ts {};
};

/// Reads kpidMTime off `index`, if the archive carries one.
static EntryTime readEntryTime(IInArchive *archive, UInt32 index) {
    EntryTime out;
    NWindows::NCOM::CPropVariant prop;
    if (archive->GetProperty(index, kpidMTime, &prop) != S_OK || prop.vt != VT_FILETIME)
        return out;

    const UInt64 ticks = ((UInt64)prop.filetime.dwHighDateTime << 32)
                       | (UInt64)prop.filetime.dwLowDateTime;

    // 1601 -> 1970. A zero FILETIME is how several formats spell "no time", and
    // anything below the epoch would wrap the subtraction.
    static const UInt64 kEpochTicks = 116444736000000000ULL;
    if (ticks < kEpochTicks)
        return out;

    const UInt64 sinceEpoch = ticks - kEpochTicks;
    out.ts.tv_sec = (time_t)(sinceEpoch / 10000000ULL);
    out.ts.tv_nsec = (long)((sinceEpoch % 10000000ULL) * 100);
    out.valid = true;
    return out;
}

/// The full Unix mode an archive gives an entry -- file type bits included, so
/// S_ISLNK works on it -- or 0 when the archive carries no mode at all.
///
/// Two formats, two places to look. Zip has a POSIX-permissions field of its
/// own and the zip handler reports it as kpidPosixAttrib. 7z has no such field:
/// it reuses the Windows attribute word and keeps the mode in its high 16 bits,
/// flagged with FILE_ATTRIBUTE_UNIX_EXTENSION (0x8000) -- the same convention
/// the write side follows in sevenzip_bridge_write.cpp. tar and the other Unix
/// formats are stored in the archive one way or the other, so asking both
/// questions is what makes this work for all of them; reading only the
/// dedicated field is issue #243, where a 7z executable extracts as 0644 and a
/// symlink as a text file holding its target.
static UInt32 readEntryUnixMode(IInArchive *archive, UInt32 index) {
    NWindows::NCOM::CPropVariant propPosix;
    if (archive->GetProperty(index, kpidPosixAttrib, &propPosix) == S_OK
        && propPosix.vt == VT_UI4)
        return propPosix.ulVal;

    static const UInt32 kUnixExtension = 0x8000;
    NWindows::NCOM::CPropVariant propAttrib;
    if (archive->GetProperty(index, kpidAttrib, &propAttrib) == S_OK
        && propAttrib.vt == VT_UI4
        && (propAttrib.ulVal & kUnixExtension) != 0)
        return propAttrib.ulVal >> 16;

    return 0;
}

/// Stamps `path` with the entry's modification time, leaving the access time
/// alone. NOFOLLOW so a symlink entry gets its own time rather than passing it
/// on to whatever it points at.
///
/// Silent on failure, like the rest of the post-extraction metadata work: a
/// wrong timestamp is not worth failing an extraction that otherwise succeeded.
static void applyEntryTime(const char *path, const EntryTime &time) {
    if (!time.valid)
        return;
    struct timespec times[2];
    times[0].tv_sec = 0;
    times[0].tv_nsec = UTIME_OMIT;
    times[1] = time.ts;
    utimensat(AT_FDCWD, path, times, AT_SYMLINK_NOFOLLOW);
}

// --- Minimal extract callback ---

class CExtractCallback final :
    public IArchiveExtractCallback,
    public ICryptoGetTextPassword,
    public CMyUnknownImp
{
    Z7_COM_UNKNOWN_IMP_2(IArchiveExtractCallback, ICryptoGetTextPassword)

public:
    CExtractCallback(IInArchive *archive, const UString &sourceName,
                     const DecodedPaths &decodedPaths, const FString &destDir,
                     const std::string &password, bool hasPassword,
                     sz_progress_callback progress = nullptr,
                     void *progressContext = nullptr)
        : _archive(archive), _sourceName(sourceName), _decodedPaths(decodedPaths),
          _destDir(destDir), _outFileStream(nullptr),
          _password(password), _hasPassword(hasPassword),
          _progress(progress), _progressContext(progressContext) {}

    // IProgress — forwards 7-Zip's byte counters to the bridge consumer.
    // Returning E_ABORT from SetCompleted cancels the whole extraction.
    Z7_COM7F_IMF(SetTotal(UInt64 total)) {
        _total = total;
        return S_OK;
    }
    Z7_COM7F_IMF(SetCompleted(const UInt64 *completeValue)) {
        if (_progress && completeValue) {
            if (!_progress(*completeValue, _total, _progressContext)) {
                aborted = true;
                return E_ABORT;
            }
        }
        return S_OK;
    }

    // IArchiveExtractCallback
    Z7_COM7F_IMF(GetStream(UInt32 index, ISequentialOutStream **outStream, Int32 askExtractMode));
    Z7_COM7F_IMF(PrepareOperation(Int32 /* askExtractMode */)) { return S_OK; }
    Z7_COM7F_IMF(SetOperationResult(Int32 opRes));

    // ICryptoGetTextPassword
    Z7_COM7F_IMF(CryptoGetTextPassword(BSTR *password));

    std::string errorMessage;
    bool aborted = false;
    /// Worst NArchive::NExtract::NOperationResult seen across the entries of
    /// this run, kOK when every entry decoded. 7-Zip reports per-entry failures
    /// through SetOperationResult and *still* returns S_OK from Extract(), so
    /// without this the caller cannot tell a wrong password from a success.
    Int32 failedOpResult = NArchive::NExtract::NOperationResult::kOK;
    /// Every entry that did not decode, in the order they came.
    std::vector<UInt32> failedEntries;
    /// What each of those ended with, an NOperationResult.
    std::vector<Int32> failedResults;
    /// Set by a test: once an encrypted entry decoded and matched, the password
    /// is right, and an encrypted entry failing after it is damaged.
    /// Extraction still reads every such failure as a wrong password.
    bool testing = false;
    bool passwordProven = false;
    /// Extracted files whose name starts with "._", i.e. candidate AppleDouble
    /// sidecars. They cannot be resolved as they arrive: a sidecar may be stored
    /// before the entry it describes, and `._x` sorts before `x`, so that is the
    /// order an archiver walking a directory tends to produce. finishExtract()
    /// drains this once every entry is on disk.
    std::vector<std::string> appleDoubleSidecars;
    /// Every path this extraction created -- files as they finish, directories as
    /// they are made. A sidecar is only ever folded into one of these. The
    /// destination is not always empty: "Extract here" writes straight into a
    /// folder of the user's own files, and "Extract to folder" reuses an existing
    /// folder on a second run. A file already sitting there that happens to match
    /// a sidecar's name is not ours to touch.
    std::set<std::string> extractedPaths;
    /// Directories this extraction created, with the time the archive gave them.
    /// Applied once every entry is on disk rather than as each directory is made:
    /// writing a file into a directory bumps its modification time again, and so
    /// does removing a sidecar from it, so a time set on creation never survives
    /// the directory's own contents.
    std::vector<std::pair<std::string, EntryTime>> directoryTimes;

    std::string destDir() const { return std::string(_destDir.Ptr(), (size_t)_destDir.Len()); }

private:
    /// Creates `dir` and records the levels that did not exist beforehand.
    /// CreateComplexDir is mkdir -p: it reports success on a directory that was
    /// already there, so only a probe before the call can tell ours from the
    /// user's.
    void createDirsRecordingNew(const FString &dir);

    IInArchive *_archive;
    UString _sourceName;  // names an entry without a path, see entryPath()
    const DecodedPaths &_decodedPaths;  // the handle's, which outlives an extraction
    FString _destDir;
    CMyComPtr<ISequentialOutStream> _outFileStream;
    FString _currentFilePath;
    UInt32 _currentIndex = 0;        // entry GetStream was last asked for
    UInt32 _currentMode = 0;         // POSIX mode from kpidPosixAttrib; 0 if unknown
    EntryTime _currentTime;          // kpidMTime of the entry being written
    bool _currentIsSymlink = false;  // entry is a Unix symlink (S_IFLNK)
    bool _currentIsEncrypted = false; // entry is encrypted (kpidEncrypted)
    std::string _password;
    bool _hasPassword;
    sz_progress_callback _progress;
    void *_progressContext;
    UInt64 _total = 0;
};

Z7_COM7F_IMF(CExtractCallback::GetStream(
    UInt32 index, ISequentialOutStream **outStream, Int32 askExtractMode))
{
    *outStream = nullptr;

    // Reset per-entry POSIX state. SetOperationResult only acts when GetStream
    // fills these in below for an actually-extracted file.
    _currentIndex = index;
    _currentFilePath.Empty();
    _currentMode = 0;
    _currentTime = EntryTime();
    _currentIsSymlink = false;

    // Remember whether this entry is encrypted: 7z AES carries no password
    // verifier, so a bad password surfaces as a data/CRC error and
    // SetOperationResult has to reinterpret it.
    NWindows::NCOM::CPropVariant propEncrypted;
    _archive->GetProperty(index, kpidEncrypted, &propEncrypted);
    _currentIsEncrypted = (propEncrypted.vt == VT_BOOL
        && propEncrypted.boolVal != VARIANT_FALSE);

    if (askExtractMode != NArchive::NExtract::NAskMode::kExtract)
        return S_OK;

    const UString filePath = entryPath(_archive, index, _sourceName, _decodedPaths);

    // Check if directory
    NWindows::NCOM::CPropVariant propIsDir;
    _archive->GetProperty(index, kpidIsDir, &propIsDir);
    bool isDir = (propIsDir.vt == VT_BOOL && propIsDir.boolVal != VARIANT_FALSE);

    // Sanitize the archive-supplied entry path to prevent Zip-Slip / path
    // traversal. This logic lives in our bridge; we do not modify 7-Zip. Split
    // on path separators (7-Zip's already-linked SplitPathToParts), then drop
    // every "", ".", and ".." segment. A leading "/" produces a leading empty
    // segment, so absolute paths are de-rooted too. The rebuilt path is always
    // relative and cannot escape _destDir.
    UStringVector rawParts;
    SplitPathToParts(filePath, rawParts);

    UString safePath;
    FOR_VECTOR (i, rawParts) {
        const UString &part = rawParts[i];
        if (part.IsEmpty() || part.IsEqualTo(".") || part.IsEqualTo(".."))
            continue;
        if (!safePath.IsEmpty())
            safePath.Add_PathSepar();
        safePath += part;
    }
    if (safePath.IsEmpty()) {
        // A folder with no path left is the destination itself -- the "./" a
        // tar of "." starts with. Nothing to create.
        if (isDir)
            return S_OK;
        safePath = L"unknown";
    }

    FString fullPath = _destDir;
    fullPath += FCHAR_PATH_SEPARATOR;
    fullPath += us2fs(safePath);

    if (isDir) {
        createDirsRecordingNew(fullPath);

        // Only a directory this extraction actually created gets the archive's
        // date. The destination is not always empty -- "Extract here" writes into
        // a folder of the user's own files -- and createDirsRecordingNew records
        // exactly the levels that did not exist beforehand, so membership is the
        // answer to "was this ours to stamp".
        const std::string created(fullPath.Ptr(), (size_t)fullPath.Len());
        if (extractedPaths.count(created) != 0)
            directoryTimes.emplace_back(created, readEntryTime(_archive, index));

        return S_OK;
    }

    // Create parent directory
    int slashPos = (int)fullPath.ReverseFind_PathSepar();
    if (slashPos >= 0) {
        FString parentDir = fullPath.Left((unsigned)slashPos);
        createDirsRecordingNew(parentDir);
    }

    auto *outFileStreamSpec = new COutFileStream;
    CMyComPtr<ISequentialOutStream> outStreamRef(outFileStreamSpec);

    if (!outFileStreamSpec->Create_ALWAYS(fullPath)) {
        errorMessage = "Failed to create output file";
        return E_FAIL;
    }

    // Capture the entry's POSIX mode so SetOperationResult can restore the exec
    // bit and turn symlink entries (7-Zip writes them as a regular file whose
    // contents are the link target) into real symlinks. Absent on non-Unix zips.
    _currentMode = readEntryUnixMode(_archive, index);
    _currentIsSymlink = S_ISLNK(_currentMode);
    _currentTime = readEntryTime(_archive, index);
    _currentFilePath = fullPath;

    _outFileStream = outStreamRef;
    *outStream = outStreamRef.Detach();
    return S_OK;
}

void CExtractCallback::createDirsRecordingNew(const FString &dir) {
    const size_t rootLen = (size_t)_destDir.Len();
    std::string path(dir.Ptr(), (size_t)dir.Len());

    // Already ours, so every level above it is too -- the common case, since
    // consecutive entries share a directory. Nothing left to work out.
    if (path.size() <= rootLen || extractedPaths.count(path) != 0) {
        NWindows::NFile::NDir::CreateComplexDir(dir);
        return;
    }

    // Work out which levels this extraction is about to bring into being, before
    // creating them. A directory already on disk belongs to whoever put it there:
    // the destination can be a folder of the user's own files, and their
    // `Resources/` must not collect metadata out of this archive just because an
    // entry happens to sit inside it. Stops at the first level that exists or is
    // already ours -- everything above that is settled.
    std::vector<std::string> fresh;
    std::string probe = path;
    while (probe.size() > rootLen && extractedPaths.count(probe) == 0) {
        struct stat st;
        if (lstat(probe.c_str(), &st) == 0)
            break;
        fresh.push_back(probe);
        const size_t slash = probe.rfind('/');
        if (slash == std::string::npos || slash < rootLen)
            break;
        probe.erase(slash);
    }

    NWindows::NFile::NDir::CreateComplexDir(dir);

    for (const std::string &level : fresh)
        extractedPaths.insert(level);
}

/// The `__MACOSX/` mirror tree, as a path component under the destination root.
static const char kSequesteredDir[] = "/__MACOSX/";

/// Maps "dir/._name" to the entry it describes, "dir/name". Empty when `path` is
/// not of that shape, including a bare "._" with nothing after it -- that would
/// name the parent directory, which must never be an unpack target.
///
/// Sidecars come in two arrangements and both have to fold onto the real entry.
/// Beside their file is one. The other is a top-level `__MACOSX/` mirror of the
/// whole tree, which is what `ditto --sequesterRsrc` writes -- and therefore what
/// Finder's "Compress" produces, so it is the common case rather than the exotic
/// one. `rootLen` is the length of the destination path, which is what makes
/// "top-level" meaningful; a `__MACOSX` further down is an ordinary directory.
static std::string appleDoubleTargetPath(const std::string &path, size_t rootLen) {
    const size_t slash = path.rfind('/');
    const size_t base = (slash == std::string::npos) ? 0 : slash + 1;
    if (path.size() < base + 3 || path.compare(base, 2, "._") != 0)
        return std::string();

    std::string target = path;
    target.erase(base, 2);

    const size_t sequesteredLen = sizeof(kSequesteredDir) - 1;
    if (target.size() > rootLen + sequesteredLen &&
        target.compare(rootLen, sequesteredLen, kSequesteredDir) == 0)
        target.erase(rootLen + 1, sequesteredLen - 1);

    return target;
}

/// Name/value of every extended attribute on `path`. False means the set could
/// not be read in full, which is the caller's cue to leave the file alone rather
/// than run something over it that it cannot put back.
static bool readExtendedAttributes(
    const char *path, std::vector<std::pair<std::string, std::string>> &out)
{
    const ssize_t namesLen = listxattr(path, nullptr, 0, XATTR_NOFOLLOW);
    if (namesLen < 0) return false;
    if (namesLen == 0) return true;

    std::string names((size_t)namesLen, '\0');
    if (listxattr(path, &names[0], (size_t)namesLen, XATTR_NOFOLLOW) != namesLen)
        return false;

    // listxattr hands back NUL-separated names in one buffer.
    for (size_t i = 0; i < (size_t)namesLen; ) {
        const std::string name(names.c_str() + i);
        i += name.size() + 1;
        if (name.empty()) continue;

        const ssize_t valueLen = getxattr(path, name.c_str(), nullptr, 0, 0, XATTR_NOFOLLOW);
        if (valueLen < 0) return false;

        std::string value((size_t)valueLen, '\0');
        if (valueLen > 0 &&
            getxattr(path, name.c_str(), &value[0], (size_t)valueLen, 0, XATTR_NOFOLLOW) != valueLen)
            return false;

        out.emplace_back(name, value);
    }
    return true;
}

/// Folds the AppleDouble sidecars collected during extraction into the files and
/// directories they describe, then removes them.
///
/// When macOS has to keep extended attributes and a resource fork somewhere that
/// cannot hold them -- a FAT stick, an SMB share -- it splits them out into a
/// sibling "._name" file. From that point the sidecar is an ordinary file on
/// disk, so any archiver that walks the folder stores it. Nothing here is
/// zip-specific: this runs per entry, for every format the bridge reads, and tar
/// and 7z carry the same sidecars. Left on disk it adds an entry to the
/// extracted tree, and inside a signed .app that breaks the code-signature seal
/// -- macOS then reports the app as damaged.
///
/// "._" is a naming convention, not a reservation, so a real file may be named
/// that way and hold anything. Two guards keep those intact:
///
///   1. The file the sidecar describes has to already exist as a regular file.
///      copyfile() with a missing destination *creates* it from the sidecar,
///      conjuring a file the archive never contained.
///   2. The sidecar is removed only once copyfile() reports success. It rejects
///      a source that is not AppleDouble, which makes it the discriminator too:
///      a plain file that merely starts with "._" fails here and stays put.
///
/// Failures are silent by design. Anything not unpacked is left exactly where
/// the extraction wrote it, so the worst case is the previous behaviour rather
/// than a failed extraction.
static void unpackAppleDoubleSidecars(const std::vector<std::string> &sidecars,
                                      const std::set<std::string> &extractedPaths,
                                      const std::string &destDir) {
    const size_t rootLen = destDir.size();

    for (const std::string &sidecar : sidecars) {
        const std::string target = appleDoubleTargetPath(sidecar, rootLen);
        if (target.empty())
            continue;

        // Only ever fold into something this extraction wrote. The destination
        // can be a folder that already held the user's files, and one of them
        // matching a sidecar's name by chance is not ours to modify.
        if (extractedPaths.count(target) == 0)
            continue;

        // Directories carry metadata too -- macOS emits `._Resources` next to a
        // bundle's `Resources/` -- so both kinds are valid targets. A symlink is
        // not: copyfile() follows it and would write to whatever it points at.
        struct stat st;
        if (lstat(target.c_str(), &st) != 0)
            continue;
        if (!S_ISREG(st.st_mode) && !S_ISDIR(st.st_mode))
            continue;

        // COPYFILE_UNPACK *replaces* the target's extended attributes rather than
        // merging into them, so everything the file already wore has to be caught
        // first and put back after. Two different reasons for that:
        //
        //   Quarantine is where macOS keeps Gatekeeper's verdict. Without this an
        //   archive could ship `Evil.app` beside a `._Evil.app` carrying no
        //   quarantine and have this extraction lift it off the bundle -- the
        //   archive deciding its own contents are trusted.
        //
        //   Everything else is the user's. An entry replaces a file that was
        //   already there, the same as `ditto` does, but the plain write keeps that
        //   file's attributes -- so Finder tags and comments survive an overwrite.
        //   They must not stop surviving just because the archive happened to carry
        //   a sidecar for that one file.
        static const char *const kQuarantine = "com.apple.quarantine";
        std::vector<std::pair<std::string, std::string>> before;
        if (!readExtendedAttributes(target.c_str(), before))
            continue;

        bool hadQuarantine = false;
        for (const auto &attr : before)
            hadQuarantine |= (attr.first == kQuarantine);

        if (copyfile(sidecar.c_str(), target.c_str(), nullptr,
                     COPYFILE_UNPACK | COPYFILE_XATTR | COPYFILE_ACL) != 0)
            continue;

        for (const auto &attr : before) {
            // Where both speak, the sidecar wins -- it is describing this very
            // file. Quarantine is the exception: it is the system's verdict on
            // where the file came from, never the archive's to restate.
            if (attr.first != kQuarantine &&
                getxattr(target.c_str(), attr.first.c_str(), nullptr, 0, 0,
                         XATTR_NOFOLLOW) >= 0)
                continue;
            setxattr(target.c_str(), attr.first.c_str(), attr.second.data(),
                     attr.second.size(), 0, XATTR_NOFOLLOW);
        }

        // No quarantine before means none after, whatever the sidecar supplied.
        if (!hadQuarantine)
            removexattr(target.c_str(), kQuarantine, XATTR_NOFOLLOW);

        unlink(sidecar.c_str());
    }

    // Emptying a `__MACOSX/` mirror leaves its directories behind, and they are
    // nothing on their own -- they only ever held sidecars. Deepest first, since
    // the set is sorted and a child sorts after its parent. rmdir refuses a
    // directory that still holds something, which is exactly the guard wanted:
    // anything the archive really kept in there stays, and so does its tree.
    const std::string sequestered = destDir + kSequesteredDir;
    for (auto it = extractedPaths.rbegin(); it != extractedPaths.rend(); ++it)
        if (it->compare(0, sequestered.size(), sequestered) == 0)
            rmdir(it->c_str());
    rmdir((destDir + "/__MACOSX").c_str());
}

// Runs once per entry after its stream is fully written. Restores POSIX metadata
// that the plain file-write above drops: the execute bit (chmod) and symbolic
// links (recreated from the target bytes 7-Zip wrote). Single choke point for all
// three sz_extract_* paths. macOS-only bridge, so FChar == char (UTF-8 paths).
Z7_COM7F_IMF(CExtractCallback::SetOperationResult(Int32 opRes))
{
    // Drop our stream reference so the file is closed/flushed before we read it
    // back, chmod it, or replace it with a symlink.
    _outFileStream.Release();

    if (opRes == NArchive::NExtract::NOperationResult::kOK && _currentIsEncrypted)
        passwordProven = true;

    if (opRes != NArchive::NExtract::NOperationResult::kOK) {
        // The entry did not decode. Whatever bytes landed on disk are garbage —
        // usually zero of them — so remove the file instead of leaving an empty
        // one that looks like a successful extraction.
        if (!_currentFilePath.IsEmpty())
            unlink(_currentFilePath.Ptr());

        // 7z AES stores no password verifier, so the only sign of a bad
        // password is that the plaintext fails its CRC. On an encrypted entry
        // that is what a wrong password looks like, not a damaged archive.
        if (_currentIsEncrypted && !(testing && passwordProven) &&
            (opRes == NArchive::NExtract::NOperationResult::kDataError ||
             opRes == NArchive::NExtract::NOperationResult::kCRCError))
            opRes = NArchive::NExtract::NOperationResult::kWrongPassword;

        // kWrongPassword wins over any other failure: it is the one the user
        // can actually do something about.
        if (failedOpResult == NArchive::NExtract::NOperationResult::kOK ||
            opRes == NArchive::NExtract::NOperationResult::kWrongPassword)
            failedOpResult = opRes;
        failedEntries.push_back(_currentIndex);
        failedResults.push_back(opRes);
        _currentIsSymlink = false;
        _currentMode = 0;
        _currentTime = EntryTime();
        _currentIsEncrypted = false;
        _currentFilePath.Empty();
        return S_OK;
    }

    if (_currentFilePath.IsEmpty()) {
        _currentIsSymlink = false;
        _currentMode = 0;
        _currentTime = EntryTime();
        return S_OK;
    }

    const char *path = _currentFilePath.Ptr();

    if (_currentIsSymlink) {
        // 7-Zip wrote the link target as this file's contents; read it back and
        // replace the file with a real symlink.
        std::string target;
        int fd = open(path, O_RDONLY | O_NOFOLLOW);
        if (fd >= 0) {
            char buf[4096];
            ssize_t n;
            while ((n = read(fd, buf, sizeof(buf))) > 0)
                target.append(buf, (size_t)n);
            close(fd);
        }
        while (!target.empty() &&
               (target.back() == '\0' || target.back() == '\n' || target.back() == '\r'))
            target.pop_back();

        if (!target.empty()) {
            unlink(path);
            if (symlink(target.c_str(), path) != 0)
                errorMessage = "Failed to create symbolic link";
        }
    } else if ((_currentMode & 07777) != 0) {
        // Restore stored permissions (notably the exec bit). Only when the archive
        // carried a mode; otherwise keep the default the file was created with.
        if (chmod(path, (mode_t)(_currentMode & 07777)) != 0)
            errorMessage = "Failed to set file permissions";
    }

    // Last, because writing the file set the time to now and the symlink branch
    // above replaced the file outright. Extended attributes go on after this in
    // finishExtract, but setting those does not touch the modification time.
    applyEntryTime(path, _currentTime);

    // Note a possible AppleDouble sidecar for finishExtract to fold in later. It
    // cannot be resolved here: the file it describes may still be ahead of us in
    // the archive.
    extractedPaths.insert(path);

    if (!_currentIsSymlink &&
        !appleDoubleTargetPath(path, (size_t)_destDir.Len()).empty())
        appleDoubleSidecars.push_back(path);

    _currentIsSymlink = false;
    _currentMode = 0;
    _currentTime = EntryTime();
    _currentFilePath.Empty();
    return S_OK;
}

Z7_COM7F_IMF(CExtractCallback::CryptoGetTextPassword(BSTR *password))
{
    if (!_hasPassword) {
        return E_ABORT;
    }
    AString aPassword(_password.c_str());
    UString uPassword;
    ConvertUTF8ToUnicode(aPassword, uPassword);
    *password = ::SysAllocString((const OLECHAR *)(const wchar_t *)uPassword);
    return S_OK;
}

/// Human-readable name for a NArchive::NExtract::NOperationResult value.
static const char *describeOpResult(Int32 opRes) {
    using namespace NArchive::NExtract;
    switch (opRes) {
        case NOperationResult::kUnsupportedMethod: return "Unsupported compression or encryption method";
        case NOperationResult::kDataError:         return "Data error";
        case NOperationResult::kCRCError:          return "CRC error";
        case NOperationResult::kUnavailable:       return "Entry data unavailable";
        case NOperationResult::kUnexpectedEnd:     return "Unexpected end of archive";
        case NOperationResult::kDataAfterEnd:      return "Unexpected data after the end of the archive";
        case NOperationResult::kIsNotArc:          return "Not an archive";
        case NOperationResult::kHeadersError:      return "Archive headers are damaged";
        case NOperationResult::kWrongPassword:     return "Wrong password";
        default:                                   return "Extraction failed";
    }
}

/// Turns an Extract() call plus the callback's recorded per-entry result into a
/// bridge result code. Shared by all three sz_extract_* entry points so none of
/// them can forget to look at the per-entry failures.
static int finishExtract(CExtractCallback *callback, HRESULT hr, char **error_out) {
    if (callback->aborted || hr == E_ABORT)
        return SZ_EXTRACT_ABORTED;

    // Every entry is on disk now, so a sidecar and the file it describes have
    // both landed whichever order the archive stored them in. Runs even when an
    // entry failed: the files that did extract should still come out complete.
    unpackAppleDoubleSidecars(callback->appleDoubleSidecars, callback->extractedPaths,
                              callback->destDir());

    // Directory times go on last of all. Every file written into a directory
    // bumps its modification time, and so does every sidecar removed from it by
    // the fold above -- a time applied any earlier would not have survived.
    for (const auto &directory : callback->directoryTimes)
        applyEntryTime(directory.first.c_str(), directory.second);

    const Int32 opRes = callback->failedOpResult;
    const bool entryFailed = opRes != NArchive::NExtract::NOperationResult::kOK;

    if (hr == S_OK && !entryFailed && callback->errorMessage.empty())
        return SZ_EXTRACT_OK;

    if (error_out) {
        std::string msg = entryFailed ? describeOpResult(opRes)
            : (callback->errorMessage.empty() ? "Extraction failed"
                                              : callback->errorMessage);
        *error_out = strdup(msg.c_str());
    }

    return opRes == NArchive::NExtract::NOperationResult::kWrongPassword
        ? SZ_EXTRACT_WRONG_PASSWORD : SZ_EXTRACT_FAILED;
}

// --- Bridge Implementation ---

extern "C" {

/// Normalizes an archive entry path for matching: forward slashes, no leading
/// separator, and no `__MACOSX/` prefix. That prefix is where
/// `ditto --sequesterRsrc` -- and so Finder's "Compress" -- keeps a mirror of the
/// tree holding nothing but sidecars, so an entry under it names the same thing
/// as the entry without it.
static std::string normalizedEntryPath(std::string path, bool *wasSequestered) {
    for (char &c : path)
        if (c == '\\') c = '/';
    while (!path.empty() && path[0] == '/')
        path.erase(0, 1);

    // The mirror's own directory entry has no trailing separator, so match it
    // both ways or the root is left behind as a visible empty folder.
    static const std::string kMirror = "__MACOSX";
    const bool sequestered =
        path.compare(0, kMirror.size(), kMirror) == 0 &&
        (path.size() == kMirror.size() || path[kMirror.size()] == '/');
    if (sequestered)
        path.erase(0, std::min(path.size(), kMirror.size() + 1));
    if (wasSequestered)
        *wasSequestered = sequestered;
    return path;
}

/// Works out which entries are AppleDouble sidecars for other entries, so the
/// listing can leave them out and an extraction can take them along.
///
/// An entry qualifies on its name and on a sibling existing under the name it
/// describes -- the content is not read here, which would mean decompressing
/// every candidate just to open an archive. Extraction still validates it, so a
/// real file that merely starts with `._` is written out as itself. The one
/// consequence is that such a file is missing from the listing and then appears
/// on disk; nothing the listing promised ever fails to arrive.
static void sz_indexAppleDoubleSidecars(SZArchiveHandle *handle) {
    IInArchive *arc = handle->activeArchive();

    std::unordered_map<std::string, UInt32> indexByPath;
    // Directories an entry path implies. An archive need not store a directory
    // entry for every level -- plenty do not -- but `._Resources` still describes
    // the `Resources/` those levels stand for, and extraction creates it.
    std::set<std::string> impliedDirs;
    std::vector<std::string> paths(handle->numItems);
    std::vector<bool> sequestered(handle->numItems, false);

    for (UInt32 i = 0; i < handle->numItems; i++) {
        NWindows::NCOM::CPropVariant propPath;
        if (arc->GetProperty(i, kpidPath, &propPath) != S_OK) continue;

        bool fromMirror = false;
        paths[i] = normalizedEntryPath(PropVariantToUTF8(propPath), &fromMirror);
        sequestered[i] = fromMirror;
        // A mirror entry never wins the name: the real entry owns it.
        if (!fromMirror && !paths[i].empty())
            indexByPath[paths[i]] = i;

        for (size_t slash = paths[i].rfind('/'); slash != std::string::npos;
             slash = paths[i].rfind('/', slash - 1)) {
            impliedDirs.insert(paths[i].substr(0, slash));
            if (slash == 0) break;
        }
    }

    handle->pathByIndex = paths;

    for (UInt32 i = 0; i < handle->numItems; i++) {
        const std::string &path = paths[i];

        // The mirror holds sidecars and the directories leading to them, and
        // nothing else -- so none of it is a file. That includes the `__MACOSX`
        // root, whose path is empty once the prefix comes off.
        if (sequestered[i])
            handle->hiddenSidecars.insert(i);

        if (path.empty()) continue;

        const size_t slash = path.rfind('/');
        const size_t base = (slash == std::string::npos) ? 0 : slash + 1;
        if (path.size() < base + 3 || path.compare(base, 2, "._") != 0)
            continue;

        std::string described = path;
        described.erase(base, 2);

        auto target = indexByPath.find(described);
        if (target != indexByPath.end()) {
            handle->hiddenSidecars.insert(i);
            handle->companions[target->second].push_back(i);
            continue;
        }

        // No entry of that name, but the path is a directory the entries imply.
        // Extraction creates it and folds the sidecar into it, so listing the
        // sidecar would again promise a file that never arrives. Nothing to hang
        // it off for selection either, so it is keyed by the directory and picked
        // up by anything extracted from inside it.
        if (impliedDirs.count(described) != 0) {
            handle->hiddenSidecars.insert(i);
            handle->directoryCompanions[described].push_back(i);
            continue;
        }

        // Nothing here for it to describe: a file like any other, however it is
        // named. Left visible unless it came out of the mirror.
        continue;
    }
}

/// Open an archive at the given filesystem path.
///
/// Tries each registered 7-Zip handler on the file, then drills into nested
/// containers (disk images containing filesystems) up to a fixed depth via
/// the `kpidMainSubfile` stream. A `deb` level is not drilled into: its
/// payload is a tar under a compression wrapper with no usable entry paths,
/// which would otherwise list as a lone `data.tar` instead of the deb's
/// members.
///
/// @param path  Filesystem path of the archive (UTF-8).
/// @param password  Password for reading encrypted headers (7z `-mhe=on`,
///   RAR `-hp`), or NULL. Also pre-sets the extraction password.
/// @param needs_password_out  If non-NULL, set to true when a handler asked
///   for a password during the open. Meaningful only on failure: it tells the
///   caller to prompt and retry rather than report an unsupported file.
/// @param error_out  If non-NULL, set to a malloc'd UTF-8 error string on
///   failure; caller must free() it.
/// @return Opaque archive handle on success, NULL on failure.
SZArchiveRef sz_open(const char *path, const char *password,
                     bool *needs_password_out, char **error_out) {
    if (needs_password_out) *needs_password_out = false;
    try {
        // Force 7-Zip to treat all narrow<->wide path conversions as UTF-8.
        // On macOS the filesystem encoding is always UTF-8, but 7-Zip's
        // load-time constructor (DllExports2.cpp) sets g_ForceToUTF8 based on
        // the C locale, which is "C"/"POSIX" in a GUI/test process. That makes
        // us2fs() route through wcstombs(), mangling non-ASCII path bytes into
        // '_' so archives with UTF-8 names (e.g. utf_你好.zip) fail to open.
        sz_force_utf8_paths();

        auto *handle = new SZArchiveHandle();
        if (password) {
            handle->password = password;
            handle->hasPassword = true;
        }

        // Open the file stream
        auto *fileStreamSpec = new CInFileStream;
        handle->fileStream = fileStreamSpec;
        FString fpath = us2fs(UString());
        {
            AString apath(path);
            UString upath;
            ConvertUTF8ToUnicode(apath, upath);
            fpath = us2fs(upath);
            handle->sourceName = upath;
        }

        if (!fileStreamSpec->Open(fpath)) {
            if (error_out)
                *error_out = strdup("Failed to open file");
            delete handle;
            return nullptr;
        }

        // Create a volume callback so SplitHandler can discover sibling
        // volume files (.002, .003, ...) by name-pattern probing. It also
        // answers header-password requests (7z -mhe=on, RAR -hp).
        COpenVolumeCallback *volCallbackSpec = new COpenVolumeCallback;
        CMyComPtr<IArchiveOpenCallback> volCallback = volCallbackSpec;
        volCallbackSpec->SetFilePath(fpath);
        volCallbackSpec->SetPassword(password);

        // Try each registered format on the file stream
        CMyComPtr<IInArchive> firstArchive;
        std::string firstFormat;
        HRESULT hr = sz_open_stream(handle->fileStream, firstArchive, firstFormat, volCallback, handle->sourceName);
        if (hr != S_OK || !firstArchive) {
            if (needs_password_out)
                *needs_password_out = volCallbackSpec->passwordRequested;
            if (error_out)
                *error_out = strdup(volCallbackSpec->passwordRequested
                    ? "The archive header is encrypted"
                    : "No suitable archive format found");
            delete handle;
            return nullptr;
        }

        // Push the first (outermost) level
        SZArchiveLevel rootLevel;
        rootLevel.archive = firstArchive;
        rootLevel.stream = handle->fileStream;
        rootLevel.format = firstFormat;
        handle->levels.push_back(rootLevel);

        // Drill into nested archives (disk images containing filesystems)
        static const int kMaxNestingDepth = 16;
        for (int depth = 0; depth < kMaxNestingDepth; depth++) {
            IInArchive *currentArc = handle->levels.back().archive;

            // Do not drill into a deb: its payload is a tar under a compression
            // wrapper whose level has no usable kpidPath, which would render a
            // lone `data.tar` instead of the deb's members.
            NWindows::NCOM::CPropVariant ownExt;
            currentArc->GetArchiveProperty(kpidExtension, &ownExt);
            if (ownExt.vt == VT_BSTR && ownExt.bstrVal
                && wcscmp(ownExt.bstrVal, L"deb") == 0)
                break;

            // Check if this archive signals a nested container
            NWindows::NCOM::CPropVariant prop;
            currentArc->GetArchiveProperty(kpidMainSubfile, &prop);
            if (prop.vt != VT_UI4)
                break;
            UInt32 mainSubfile = prop.ulVal;

            // Validate index
            UInt32 itemCount = 0;
            currentArc->GetNumberOfItems(&itemCount);
            if (mainSubfile >= itemCount)
                break;

            // Get IInArchiveGetStream from current archive
            CMyComPtr<IInArchiveGetStream> getStream;
            if (currentArc->QueryInterface(
                    IID_IInArchiveGetStream_Local,
                    (void **)&getStream) != S_OK || !getStream)
                break;

            // Extract the sub-stream
            CMyComPtr<ISequentialInStream> subSeqStream;
            if (getStream->GetStream(mainSubfile, &subSeqStream) != S_OK
                || !subSeqStream)
                break;

            // Need seekable IInStream for archive opening
            CMyComPtr<IInStream> subStream;
            if (subSeqStream->QueryInterface(
                    IID_IInStream_Local,
                    (void **)&subStream) != S_OK || !subStream)
                break;

            // Try to open the sub-stream as a new archive, with the password: a 7z
            // split into volumes sits inside the "Split" level, and with its names
            // encrypted it cannot open without one. Stopping short would show the
            // joined volumes as a single file.
            const UString subName = entryPath(currentArc, mainSubfile, handle->sourceName);
            CMyComPtr<IInArchive> innerArchive;
            std::string innerFormat;
            CNestedOpenCallback *nestedSpec = new CNestedOpenCallback(password);
            CMyComPtr<IArchiveOpenCallback> nestedCallback = nestedSpec;
            if (sz_open_stream(subStream, innerArchive, innerFormat, nestedCallback, subName) != S_OK) {
                if (nestedSpec->passwordRequested) {
                    if (needs_password_out) *needs_password_out = true;
                    if (error_out) *error_out = strdup("The archive header is encrypted");
                    delete handle;
                    return nullptr;
                }
                break;
            }

            // the main subfile is what the new level was read from
            handle->sourceName = subName;

            // Push the new level
            SZArchiveLevel level;
            level.archive = innerArchive;
            level.stream = subStream;
            level.format = innerFormat;
            handle->levels.push_back(level);
        }

        // Entry count comes from the innermost archive
        UInt32 numItems = 0;
        handle->activeArchive()->GetNumberOfItems(&numItems);
        handle->numItems = numItems;

        sz_indexAppleDoubleSidecars(handle);

        // Cache IArchiveGetRawProps if the archive supports it
        handle->activeArchive()->QueryInterface(
            IID_IArchiveGetRawProps_Local,
            (void **)&handle->rawProps);

        // Check if this is a tree-based archive (disk images etc.)
        if (handle->rawProps) {
            NWindows::NCOM::CPropVariant propIsTree;
            handle->activeArchive()->GetArchiveProperty(kpidIsTree, &propIsTree);
            handle->isTree = (propIsTree.vt == VT_BOOL
                && propIsTree.boolVal != VARIANT_FALSE);
        }

        return static_cast<SZArchiveRef>(handle);
    } catch (...) {
        if (error_out)
            *error_out = strdup("Internal error during archive open");
        return nullptr;
    }
}

void sz_set_password(SZArchiveRef archive, const char *password) {
    if (!archive) return;
    auto *handle = static_cast<SZArchiveHandle *>(archive);
    if (password) {
        handle->password = password;
        handle->hasPassword = true;
    } else {
        handle->password.clear();
        handle->hasPassword = false;
    }
}

void sz_close(SZArchiveRef archive) {
    if (!archive) return;
    try {
        auto *handle = static_cast<SZArchiveHandle *>(archive);
        // Close archives in reverse order (innermost first)
        for (auto it = handle->levels.rbegin();
             it != handle->levels.rend(); ++it) {
            if (it->archive)
                it->archive->Close();
        }
        delete handle;
    } catch (...) {
        // Silently swallow exceptions during cleanup
    }
}

int32_t sz_entry_count(SZArchiveRef archive) {
    if (!archive) return -1;
    try {
        auto *handle = static_cast<SZArchiveHandle *>(archive);
        return static_cast<int32_t>(handle->numItems);
    } catch (...) {
        return -1;
    }
}

int32_t sz_sidecar_target(SZArchiveRef archive, uint32_t index) {
    if (!archive) return -1;
    auto *handle = static_cast<SZArchiveHandle *>(archive);
    for (const auto &pair : handle->companions)
        for (UInt32 sidecar : pair.second)
            if (sidecar == index) return (int32_t)pair.first;
    return -1;
}

/// A string property of one entry, kept alive by the handle; NULL when absent.
static const char *entryString(SZArchiveRef archive, uint32_t index, PROPID propID) {
    if (!archive) return nullptr;
    try {
        auto *handle = static_cast<SZArchiveHandle *>(archive);
        if (index >= handle->numItems) return nullptr;
        NWindows::NCOM::CPropVariant prop;
        if (handle->activeArchive()->GetProperty(index, propID, &prop) != S_OK
            || prop.vt != VT_BSTR || !prop.bstrVal)
            return nullptr;
        return handle->storeString(UStringToUTF8(UString(prop.bstrVal)));
    } catch (...) {
        return nullptr;
    }
}

const char *sz_entry_path(SZArchiveRef archive, uint32_t index) {
    if (archive) {
        auto *handle = static_cast<SZArchiveHandle *>(archive);
        const auto decoded = handle->decodedPaths.find(index);
        if (decoded != handle->decodedPaths.end())
            return handle->storeString(UStringToUTF8(decoded->second));
    }
    return entryString(archive, index, kpidPath);
}

bool sz_has_undecoded_paths(SZArchiveRef archive) {
    if (!archive) return false;
    auto *handle = static_cast<SZArchiveHandle *>(archive);
    // U+EF80 to U+EFFF in UTF-8
    for (const std::string &path : handle->pathByIndex)
        if (path.find("\xEE\xBE") != std::string::npos || path.find("\xEE\xBF") != std::string::npos)
            return true;
    return false;
}

bool sz_has_non_ascii_paths(SZArchiveRef archive) {
    if (!archive) return false;
    auto *handle = static_cast<SZArchiveHandle *>(archive);
    for (const std::string &path : handle->pathByIndex)
        for (const unsigned char byte : path)
            if (byte >= 0x80) return true;
    return false;
}

bool sz_entry_declares_utf8(SZArchiveRef archive, uint32_t index) {
    const char *format = sz_format_name(archive);
    if (!format) return false;
    const bool zip = strcmp(format, "zip") == 0, tar = strcmp(format, "tar") == 0;
    if (!zip && !tar) return false;
    const char *characts = entryString(archive, index, kpidCharacts);
    if (!characts) return false;
    std::istringstream tokens(characts);
    for (std::string token; tokens >> token;)
        if (zip ? (token == "UTF8" || token == "up") : token == "pax_path") return true;
    return false;
}

void sz_set_entry_path(SZArchiveRef archive, uint32_t index, const char *path) {
    if (!archive || !path) return;
    auto *handle = static_cast<SZArchiveHandle *>(archive);
    UString decoded;
    ConvertUTF8ToUnicode(AString(path), decoded);
    handle->decodedPaths[index] = decoded;
}

const char *sz_entry_method(SZArchiveRef archive, uint32_t index) {
    return entryString(archive, index, kpidMethod);
}

const char *sz_format_name(SZArchiveRef archive) {
    if (!archive) return nullptr;
    auto *handle = static_cast<SZArchiveHandle *>(archive);
    // the innermost level: the one the entries are listed from
    if (handle->levels.empty() || handle->levels.back().format.empty()) return nullptr;
    return handle->levels.back().format.c_str();
}

/// A name for each standard archive-level property 7-Zip's handlers report,
/// or NULL. Their own properties come with a name; one neither names shows as
/// its number.
static const char *ArchivePropertyName(PROPID id) {
    switch (id) {
    case kpidMainSubfile: return "Main subfile";
    case kpidPath: return "Path";
    case kpidName: return "Name";
    case kpidExtension: return "Extension";
    case kpidSize: return "Size";
    case kpidPackSize: return "Packed size";
    case kpidCTime: return "Created";
    case kpidMTime: return "Modified";
    case kpidSolid: return "Solid";
    case kpidCommented: return "Commented";
    case kpidEncrypted: return "Encrypted";
    case kpidCRC: return "CRC";
    case kpidMethod: return "Method";
    case kpidHostOS: return "Host OS";
    case kpidFileSystem: return "File system";
    case kpidComment: return "Comment";
    case kpidNumSubFiles: return "Files";
    case kpidUnpackVer: return "Version needed";
    case kpidVolume: return "Volume";
    case kpidIsVolume: return "Is volume";
    case kpidOffset: return "Offset";
    case kpidNumBlocks: return "Blocks";
    case kpidNumVolumes: return "Volumes";
    case kpidBit64: return "64-bit";
    case kpidBigEndian: return "Big-endian";
    case kpidCpu: return "CPU";
    case kpidPhySize: return "Physical size";
    case kpidHeadersSize: return "Headers size";
    case kpidChecksum: return "Checksum";
    case kpidCharacts: return "Characteristics";
    case kpidVa: return "Virtual address";
    case kpidId: return "ID";
    case kpidCreatorApp: return "Creator";
    case kpidSectorSize: return "Sector size";
    case kpidError: return "Error";
    case kpidFreeSpace: return "Free space";
    case kpidClusterSize: return "Cluster size";
    case kpidVolumeName: return "Volume name";
    case kpidIsTree: return "Is tree";
    case kpidErrorFlags: return "Error flags";
    case kpidWarningFlags: return "Warning flags";
    case kpidWarning: return "Warning";
    case kpidNumStreams: return "Streams";
    case kpidTotalPhySize: return "Total physical size";
    case kpidVolumeIndex: return "Volume index";
    case kpidSubType: return "Subtype";
    case kpidShortComment: return "Short comment";
    case kpidCodePage: return "Code page";
    case kpidIsNotArcType: return "Not an archive type";
    case kpidPhySizeCantBeDetected: return "Physical size unknown";
    case kpidTailSize: return "Tail size";
    case kpidEmbeddedStubSize: return "Embedded stub size";
    default: return nullptr;
    }
}

/// `kpv_ErrorFlags_*` bits by name, as 7-Zip's own messages call them.
static std::string ErrorFlagsToString(UInt32 flags) {
    static const struct { UInt32 bit; const char *name; } kFlags[] = {
        { kpv_ErrorFlags_IsNotArc, "isNotArc" },
        { kpv_ErrorFlags_HeadersError, "headersError" },
        { kpv_ErrorFlags_EncryptedHeadersError, "encryptedHeadersError" },
        { kpv_ErrorFlags_UnavailableStart, "unavailableStart" },
        { kpv_ErrorFlags_UnconfirmedStart, "unconfirmedStart" },
        { kpv_ErrorFlags_UnexpectedEnd, "unexpectedEnd" },
        { kpv_ErrorFlags_DataAfterEnd, "dataAfterEnd" },
        { kpv_ErrorFlags_UnsupportedMethod, "unsupportedMethod" },
        { kpv_ErrorFlags_UnsupportedFeature, "unsupportedFeature" },
        { kpv_ErrorFlags_DataError, "dataError" },
        { kpv_ErrorFlags_CrcError, "crcError" },
    };
    std::string s;
    for (const auto &flag : kFlags) {
        if ((flags & flag.bit) == 0) continue;
        if (!s.empty()) s += ",";
        s += flag.name;
    }
    UInt32 known = 0;
    for (const auto &flag : kFlags) known |= flag.bit;
    if ((flags & ~known) != 0) {
        char hex[16];
        snprintf(hex, sizeof hex, "0x%X", (unsigned)(flags & ~known));
        if (!s.empty()) s += ",";
        s += hex;
    }
    return s;
}

char *sz_archive_properties(SZArchiveRef archive) {
    if (!archive) return nullptr;
    try {
        auto *handle = static_cast<SZArchiveHandle *>(archive);
        // Asked of every level whether its handler lists them or not: they are
        // where an open that went wrong says why, and how much of the file the
        // archive takes up.
        static const PROPID kAlwaysAsked[] = {
            kpidPhySize, kpidHeadersSize, kpidOffset, kpidTailSize, kpidEmbeddedStubSize,
            kpidPhySizeCantBeDetected, kpidErrorFlags, kpidWarningFlags, kpidError, kpidWarning,
            kpidIsNotArcType, kpidMainSubfile, kpidIsVolume, kpidNumVolumes, kpidVolumeIndex,
            kpidTotalPhySize, kpidCodePage,
        };
        std::string out;
        for (size_t level = 0; level < handle->levels.size(); level++) {
            IInArchive *arc = handle->levels[level].archive;
            std::vector<std::pair<PROPID, UString>> props;
            for (PROPID id : kAlwaysAsked) props.push_back({ id, UString() });
            UInt32 numProps = 0;
            if (arc->GetNumberOfArchiveProperties(&numProps) == S_OK) {
                for (UInt32 i = 0; i < numProps; i++) {
                    CMyComBSTR name;
                    PROPID id;
                    VARTYPE vt;
                    if (arc->GetArchivePropertyInfo(i, &name, &id, &vt) != S_OK) continue;
                    bool known = false;
                    for (const auto &p : props) known = known || p.first == id;
                    if (!known) props.push_back({ id, name ? UString((const wchar_t *)name) : UString() });
                }
            }
            for (const auto &p : props) {
                NWindows::NCOM::CPropVariant prop;
                if (arc->GetArchiveProperty(p.first, &prop) != S_OK || prop.vt == VT_EMPTY) continue;
                std::string value;
                if (p.first == kpidErrorFlags || p.first == kpidWarningFlags) {
                    if (prop.vt != VT_UI4 || prop.ulVal == 0) continue;
                    value = ErrorFlagsToString(prop.ulVal);
                } else if (prop.vt == VT_BSTR) {
                    UString text = prop.bstrVal ? UString(prop.bstrVal) : UString();
                    // The user's own words, or a name of theirs: shown by length only,
                    // so the result can be shown and sent as it is.
                    if (p.first == kpidComment || p.first == kpidShortComment
                        || p.first == kpidPath || p.first == kpidName) {
                        value = "<" + std::to_string(text.Len()) + " characters>";
                    } else {
                        value = UStringToUTF8(text);
                    }
                } else {
                    char buffer[64];
                    ConvertPropVariantToShortString(prop, buffer);
                    value = buffer;
                }
                if (value.empty()) continue;
                for (char &c : value)
                    if (c == '\t' || c == '\n' || c == '\r') c = ' ';
                const char *known = ArchivePropertyName(p.first);
                std::string name = known ? known
                    : !p.second.IsEmpty() ? UStringToUTF8(p.second)
                    : "Property " + std::to_string(p.first);
                out += std::to_string(level) + "\t" + std::to_string(p.first) + "\t"
                    + name + "\t" + value + "\n";
            }
        }
        return strdup(out.c_str());
    } catch (...) {
        return nullptr;
    }
}

bool sz_get_entry(SZArchiveRef archive, uint32_t index, SZEntry *entry_out) {
    if (!archive || !entry_out) return false;
    try {
        auto *handle = static_cast<SZArchiveHandle *>(archive);
        if (index >= handle->numItems) return false;

        // Skip AppleDouble sidecars and the `__MACOSX/` mirror that holds them.
        // They carry another entry's extended attributes and resource fork, not
        // contents of their own, and extraction folds them into the entry they
        // describe -- so listing them would promise files that deliberately do
        // not arrive. Alternate streams below are the same metadata in the form
        // 7-Zip models natively, and have always been skipped.
        if (handle->hiddenSidecars.count(index) != 0) return false;

        // Skip alternate streams (macOS xattr, NTFS ADS)
        IInArchive *arc = handle->activeArchive();
        NWindows::NCOM::CPropVariant propAltStream;
        arc->GetProperty(index, kpidIsAltStream, &propAltStream);
        if (propAltStream.vt == VT_BOOL
            && propAltStream.boolVal != VARIANT_FALSE)
            return false;

        memset(entry_out, 0, sizeof(SZEntry));
        entry_out->index = index;
        entry_out->mtime = -1;
        entry_out->is_alt_stream = false;

        // Path, named as CExtractCallback names the file it writes
        const std::string pathStr = UStringToUTF8(entryPath(arc, index, handle->sourceName, handle->decodedPaths));
        entry_out->path = handle->storeString(pathStr);

        // Parent index and name (tree-aware)
        if (handle->rawProps && handle->isTree) {
            // Tree-based format: get parent from IArchiveGetRawProps
            UInt32 parent = (UInt32)(Int32)-1;
            UInt32 parentType = 0;
            handle->rawProps->GetParent(index, &parent, &parentType);
            entry_out->parent_index = (parent == (UInt32)(Int32)-1)
                ? -1 : (int32_t)parent;

            // Get name via GetRawProp (faster than GetProperty)
            const void *nameData = nullptr;
            UInt32 nameSize = 0;
            UInt32 namePropType = 0;
            handle->rawProps->GetRawProp(index, kpidName,
                &nameData, &nameSize, &namePropType);
            if (nameData && nameSize > 0) {
                // Raw prop returns wchar_t* (LE) or UTF-8
                if (namePropType == NPropDataType::kUtf8z) {
                    entry_out->name = handle->storeString(
                        std::string((const char *)nameData));
                } else {
                    // wchar_t* zero-terminated little-endian
                    UString us((const wchar_t *)nameData);
                    entry_out->name = handle->storeString(UStringToUTF8(us));
                }
            } else {
                // Fallback: extract from path
                auto pos = pathStr.rfind('/');
                if (pos == std::string::npos) pos = pathStr.rfind('\\');
                entry_out->name = handle->storeString(
                    pos != std::string::npos ? pathStr.substr(pos + 1) : pathStr);
            }
        } else {
            // Non-tree format: derive name from path
            entry_out->parent_index = -1;
            auto pos = pathStr.rfind('/');
            if (pos == std::string::npos) pos = pathStr.rfind('\\');
            entry_out->name = handle->storeString(
                pos != std::string::npos ? pathStr.substr(pos + 1) : pathStr);
        }

        // Size
        NWindows::NCOM::CPropVariant propSize;
        arc->GetProperty(index, kpidSize, &propSize);
        if (propSize.vt == VT_UI8)
            entry_out->size = propSize.uhVal.QuadPart;
        else if (propSize.vt == VT_UI4)
            entry_out->size = propSize.ulVal;

        // Packed size
        NWindows::NCOM::CPropVariant propPackSize;
        arc->GetProperty(index, kpidPackSize, &propPackSize);
        if (propPackSize.vt == VT_UI8)
            entry_out->packed_size = propPackSize.uhVal.QuadPart;
        else if (propPackSize.vt == VT_UI4)
            entry_out->packed_size = propPackSize.ulVal;

        // Attributes
        NWindows::NCOM::CPropVariant propAttrib;
        arc->GetProperty(index, kpidAttrib, &propAttrib);
        if (propAttrib.vt == VT_UI4)
            entry_out->attributes = propAttrib.ulVal;

        // POSIX permissions
        entry_out->posix_permissions = readEntryUnixMode(arc, index) & 0xFFFF;

        // Is directory
        NWindows::NCOM::CPropVariant propIsDir;
        arc->GetProperty(index, kpidIsDir, &propIsDir);
        entry_out->is_directory =
            (propIsDir.vt == VT_BOOL && propIsDir.boolVal != VARIANT_FALSE);

        // Is encrypted
        NWindows::NCOM::CPropVariant propEncrypted;
        arc->GetProperty(index, kpidEncrypted, &propEncrypted);
        entry_out->is_encrypted =
            (propEncrypted.vt == VT_BOOL && propEncrypted.boolVal != VARIANT_FALSE);

        // Modification time
        NWindows::NCOM::CPropVariant propMTime;
        arc->GetProperty(index, kpidMTime, &propMTime);
        if (propMTime.vt == VT_FILETIME) {
            entry_out->mtime = FileTimeToUnixEpoch(propMTime.filetime);
        }

        return true;
    } catch (...) {
        return false;
    }
}

int sz_extract_entry(SZArchiveRef archive, uint32_t index,
                     const char *dest_dir, char **error_out) {
    if (!archive || !dest_dir) {
        if (error_out) *error_out = strdup("Invalid arguments");
        return -1;
    }
    try {
        auto *handle = static_cast<SZArchiveHandle *>(archive);

        AString aDest(dest_dir);
        UString uDest;
        ConvertUTF8ToUnicode(aDest, uDest);
        FString fDest = us2fs(uDest);

        auto *callback = new CExtractCallback(handle->activeArchive(), handle->sourceName,
                                                handle->decodedPaths, fDest,
                                                handle->password, handle->hasPassword);
        CMyComPtr<IArchiveExtractCallback> callbackRef(callback);

        const UInt32 indices[1] = { index };
        HRESULT hr = handle->activeArchive()->Extract(indices, 1, 0, callback);

        return finishExtract(callback, hr, error_out);
    } catch (...) {
        if (error_out) *error_out = strdup("Internal error during extraction");
        return -1;
    }
}

int sz_extract_entries(SZArchiveRef archive, const uint32_t *indices,
                       uint32_t count, const char *dest_dir,
                       sz_progress_callback progress, void *progress_context,
                       char **error_out) {
    if (!archive || !dest_dir || (!indices && count > 0)) {
        if (error_out) *error_out = strdup("Invalid arguments");
        return SZ_EXTRACT_FAILED;
    }
    if (count == 0) return SZ_EXTRACT_OK;
    try {
        auto *handle = static_cast<SZArchiveHandle *>(archive);

        AString aDest(dest_dir);
        UString uDest;
        ConvertUTF8ToUnicode(aDest, uDest);
        FString fDest = us2fs(uDest);

        auto *callback = new CExtractCallback(handle->activeArchive(), handle->sourceName,
                                                handle->decodedPaths, fDest,
                                                handle->password, handle->hasPassword,
                                                progress, progress_context);
        CMyComPtr<IArchiveExtractCallback> callbackRef(callback);

        // Sidecars are not in the listing, so a selection cannot name them. Pull
        // in the ones describing what was asked for, or the entries come out
        // stripped of the metadata the archive was carrying for them.
        const std::vector<UInt32> expanded = handle->withCompanions(indices, count);

        HRESULT hr = handle->activeArchive()->Extract(
            expanded.data(), (UInt32)expanded.size(), 0, callback);

        return finishExtract(callback, hr, error_out);
    } catch (...) {
        if (error_out) *error_out = strdup("Internal error during extraction");
        return SZ_EXTRACT_FAILED;
    }
}

int sz_extract_all(SZArchiveRef archive, const char *dest_dir,
                   sz_progress_callback progress, void *progress_context,
                   char **error_out) {
    if (!archive || !dest_dir) {
        if (error_out) *error_out = strdup("Invalid arguments");
        return SZ_EXTRACT_FAILED;
    }
    try {
        auto *handle = static_cast<SZArchiveHandle *>(archive);

        AString aDest(dest_dir);
        UString uDest;
        ConvertUTF8ToUnicode(aDest, uDest);
        FString fDest = us2fs(uDest);

        auto *callback = new CExtractCallback(handle->activeArchive(), handle->sourceName,
                                                handle->decodedPaths, fDest,
                                                handle->password, handle->hasPassword,
                                                progress, progress_context);
        CMyComPtr<IArchiveExtractCallback> callbackRef(callback);

        HRESULT hr = handle->activeArchive()->Extract(
            nullptr, (UInt32)(Int32)-1, 0, callback);

        return finishExtract(callback, hr, error_out);
    } catch (...) {
        if (error_out) *error_out = strdup("Internal error during extraction");
        return SZ_EXTRACT_FAILED;
    }
}

/// Whether `archive` reports damage of its own: an error flag or an error
/// message, as 7-Zip's own client counts them, or a checksum of its own that
/// doesn't match, which 7-Zip only warns of (a dmg's, a xar's table of
/// contents). Other warnings are left out, as there: a zip the way Nextcloud
/// writes it warns of a headers error and holds nothing that is wrong.
/// What it reports goes into `found` as kpv_ErrorFlags_* bits, the checksum as
/// kpv_ErrorFlags_CrcError, and its message into `message` unless one is there.
static bool reportsDamage(IInArchive *archive, UInt32 &found, std::string &message) {
    UInt32 own = 0;
    NWindows::NCOM::CPropVariant flags;
    if (archive->GetArchiveProperty(kpidErrorFlags, &flags) == S_OK && flags.vt == VT_UI4)
        own |= flags.ulVal;
    NWindows::NCOM::CPropVariant warnings;
    if (archive->GetArchiveProperty(kpidWarningFlags, &warnings) == S_OK && warnings.vt == VT_UI4)
        own |= warnings.ulVal & kpv_ErrorFlags_CrcError;
    found |= own;
    NWindows::NCOM::CPropVariant error;
    const bool hasMessage = archive->GetArchiveProperty(kpidError, &error) == S_OK
        && error.vt != VT_EMPTY;
    if (hasMessage && message.empty())
        message = PropVariantToUTF8(error);
    return own != 0 || hasMessage;
}

int sz_test_all(SZArchiveRef archive,
                sz_progress_callback progress, void *progress_context,
                uint32_t **damaged_out, int32_t **damaged_results_out,
                uint32_t *damaged_count_out,
                bool *archive_damaged_out, uint32_t *archive_flags_out,
                char **archive_message_out, char **error_out) {
    if (damaged_out) *damaged_out = nullptr;
    if (damaged_results_out) *damaged_results_out = nullptr;
    if (damaged_count_out) *damaged_count_out = 0;
    if (archive_damaged_out) *archive_damaged_out = false;
    if (archive_flags_out) *archive_flags_out = 0;
    if (archive_message_out) *archive_message_out = nullptr;
    if (!archive) {
        if (error_out) *error_out = strdup("Invalid arguments");
        return SZ_EXTRACT_FAILED;
    }
    try {
        auto *handle = static_cast<SZArchiveHandle *>(archive);

        // No destination: in test mode the callback hands out no stream, and
        // the handler decodes each entry into nothing.
        auto *callback = new CExtractCallback(handle->activeArchive(), handle->sourceName,
                                                handle->decodedPaths, FString(),
                                                handle->password, handle->hasPassword,
                                                progress, progress_context);
        CMyComPtr<IArchiveExtractCallback> callbackRef(callback);
        callback->testing = true;

        const HRESULT hr = handle->activeArchive()->Extract(
            nullptr, (UInt32)(Int32)-1, 1, callback);

        if (callback->aborted || hr == E_ABORT)
            return SZ_EXTRACT_ABORTED;
        if (callback->failedOpResult == NArchive::NExtract::NOperationResult::kWrongPassword)
            return SZ_EXTRACT_WRONG_PASSWORD;
        // S_FALSE is a handler's word for data that is broken, with no entry to
        // blame. Anything else is the test failing, not the archive.
        if (hr != S_OK && hr != S_FALSE) {
            if (error_out) *error_out = strdup("The archive could not be tested");
            return SZ_EXTRACT_FAILED;
        }

        // Asked after the run, since some handlers find out while decoding: xz
        // reports there what its decoder ran into.
        bool archiveDamaged = hr == S_FALSE;
        UInt32 archiveFlags = 0;
        std::string archiveMessage;
        for (const SZArchiveLevel &level : handle->levels)
            archiveDamaged = reportsDamage(level.archive, archiveFlags, archiveMessage) || archiveDamaged;

        const std::vector<UInt32> &damaged = callback->failedEntries;
        if (archive_damaged_out) *archive_damaged_out = archiveDamaged;
        if (archive_flags_out) *archive_flags_out = archiveFlags;
        // only for the log: without it, nothing is lost
        if (archive_message_out && !archiveMessage.empty())
            *archive_message_out = strdup(archiveMessage.c_str());
        if (!damaged.empty() && damaged_out && damaged_count_out) {
            *damaged_out = (uint32_t *)malloc(damaged.size() * sizeof(uint32_t));
            int32_t *results = damaged_results_out
                ? (int32_t *)malloc(damaged.size() * sizeof(int32_t)) : nullptr;
            // without the lists, damage would read as none
            if (!*damaged_out || (damaged_results_out && !results)) {
                free(*damaged_out);
                *damaged_out = nullptr;
                free(results);
                if (error_out) *error_out = strdup("The archive could not be tested");
                return SZ_EXTRACT_FAILED;
            }
            std::copy(damaged.begin(), damaged.end(), *damaged_out);
            if (results) {
                std::copy(callback->failedResults.begin(), callback->failedResults.end(), results);
                *damaged_results_out = results;
            }
            *damaged_count_out = (uint32_t)damaged.size();
        }
        return damaged.empty() && !archiveDamaged ? SZ_EXTRACT_OK : SZ_TEST_DAMAGED;
    } catch (...) {
        if (error_out) *error_out = strdup("Internal error during the test");
        return SZ_EXTRACT_FAILED;
    }
}

bool sz_is_tree(SZArchiveRef archive) {
    if (!archive) return false;
    try {
        auto *handle = static_cast<SZArchiveHandle *>(archive);
        return handle->isTree;
    } catch (...) {
        return false;
    }
}

const char* sz_version(void) {
    return MY_VERSION;
}

} // extern "C"

