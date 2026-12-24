#define AVMediaType FFmpegAVMediaType
#import "FFmpegBridge.h"
#undef AVMediaType

extern "C" {
#include <libavutil/mathematics.h>
}

#import "DVDVideo.h"
#import "DiscTitleDescriptor.h"
#import "FFmpegDemuxer.h"

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstring>
#include <deque>
#include <fcntl.h>
#include <memory>
#include <string>
#include <sys/stat.h>
#include <unistd.h>
#include <unordered_map>
#include <vector>

// libudfread C API (linked via -ludfread in Frameworks/FFmpeg/{macos,ios}/lib/libudfread.a).
extern "C" {
struct udfread;
struct udfread_file;
struct udfread_dir;
struct udfread_dirent {
  unsigned int d_type;
  const char *d_name;
};

struct udfread *udfread_init(void);
int udfread_open(struct udfread *p, const char *path);
void udfread_close(struct udfread *p);
struct udfread_dir *udfread_opendir(struct udfread *p, const char *path);
struct udfread_dirent *udfread_readdir(struct udfread_dir *p, struct udfread_dirent *entry);
void udfread_closedir(struct udfread_dir *p);
struct udfread_file *udfread_file_open(struct udfread *p, const char *path);
void udfread_file_close(struct udfread_file *p);
int64_t udfread_file_size(struct udfread_file *p);
int64_t udfread_file_seek(struct udfread_file *p, int64_t pos, int whence);
ssize_t udfread_file_read(struct udfread_file *p, void *buf, size_t bytes);
}

namespace {

constexpr uint32_t kDVDSectorSize = 2048;
constexpr uint64_t kDVDTimeBase = 90000;

uint16_t read16BE(const uint8_t *p) {
  return (uint16_t(p[0]) << 8) | p[1];
}

uint32_t read32BE(const uint8_t *p) {
  return (uint32_t(read16BE(p)) << 16) | read16BE(p + 2);
}

uint32_t read32LE(const uint8_t *p) {
  return uint32_t(p[0]) | (uint32_t(p[1]) << 8) | (uint32_t(p[2]) << 16) |
         (uint32_t(p[3]) << 24);
}

uint32_t gcd32(uint32_t a, uint32_t b) {
  while (b != 0) {
    uint32_t t = a % b;
    a = b;
    b = t;
  }
  return a ? a : 1;
}

std::string toUpperASCII(const std::string &s) {
  std::string out = s;
  for (char &c : out)
    c = static_cast<char>(std::toupper(static_cast<unsigned char>(c)));
  return out;
}

uint64_t parseDVDBCDTime90k(const uint8_t *bcd) {
  auto fromBCD = [](uint8_t v) -> uint64_t {
    return uint64_t((v >> 4) * 10 + (v & 0x0F));
  };
  uint64_t hh = fromBCD(bcd[0]);
  uint64_t mm = fromBCD(bcd[1]);
  uint64_t ss = fromBCD(bcd[2]);
  uint64_t frames = fromBCD(bcd[3] & 0x3F);
  uint8_t rateCode = (bcd[3] >> 6) & 0x03;
  uint64_t ticksPerFrame = (rateCode == 1) ? 3600 : 3000; // 25fps vs 30fps
  return ((hh * 3600 + mm * 60 + ss) * kDVDTimeBase) + frames * ticksPerFrame;
}

NSString *iso639_1ToCode(const uint8_t *bytes) {
  if (!std::isalpha(bytes[0]) || !std::isalpha(bytes[1]))
    return nil;
  char lower[3] = {
      static_cast<char>(std::tolower(bytes[0])),
      static_cast<char>(std::tolower(bytes[1])),
      '\0',
  };
  return [NSString stringWithUTF8String:lower];
}

// MARK: - DVDVolume Abstraction

class DVDVolume {
public:
  virtual ~DVDVolume() = default;
  virtual bool hasFile(const std::string &upperName) const = 0;
  virtual NSData *readFile(const std::string &upperName) const = 0;
  virtual bool readVTSSector(int vts, uint32_t sector, uint8_t *outSector) = 0;
  virtual uint32_t totalVTSSectors(int vts) = 0;
  virtual bool readMenuSector(int vts, uint32_t sector, uint8_t *outSector) = 0;
  virtual uint32_t totalMenuSectors(int vts) = 0;
};

static std::string menuVOBFileName(int vts) {
  if (vts == 0)
    return "VIDEO_TS.VOB";
  char name[32];
  snprintf(name, sizeof(name), "VTS_%02d_0.VOB", vts);
  return name;
}

class FolderDVDVolume : public DVDVolume {
public:
  static std::unique_ptr<FolderDVDVolume> open(NSURL *url) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSNumber *isDir = nil;
    if (![url getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil] || !isDir.boolValue)
      return nullptr;

    NSURL *videoTSURL = findVideoTSFolder(url, fm);
    if (!videoTSURL)
      return nullptr;

    NSArray<NSURL *> *items = [fm contentsOfDirectoryAtURL:videoTSURL
                                includingPropertiesForKeys:@[NSURLIsRegularFileKey, NSURLFileSizeKey]
                                                   options:NSDirectoryEnumerationSkipsHiddenFiles
                                                     error:nil];
    std::unordered_map<std::string, NSURL *> files;
    for (NSURL *item in items) {
      NSNumber *isReg = nil;
      if ([item getResourceValue:&isReg forKey:NSURLIsRegularFileKey error:nil] && isReg.boolValue) {
        files[toUpperASCII(item.lastPathComponent.UTF8String)] = item;
      }
    }
    if (files.find("VIDEO_TS.IFO") == files.end())
      return nullptr;
    return std::unique_ptr<FolderDVDVolume>(new FolderDVDVolume(std::move(files)));
  }

  ~FolderDVDVolume() override {
    for (auto &kv : vobSegments_) {
      for (auto &seg : kv.second) {
        if (seg.fd >= 0)
          ::close(seg.fd);
      }
    }
    for (auto &kv : menuSegments_) {
      if (kv.second.fd >= 0)
        ::close(kv.second.fd);
    }
  }

  bool hasFile(const std::string &upperName) const override {
    return files_.find(upperName) != files_.end();
  }

  NSData *readFile(const std::string &upperName) const override {
    auto it = files_.find(upperName);
    if (it == files_.end())
      return nil;
    NSNumber *size = nil;
    if (![it->second getResourceValue:&size forKey:NSURLFileSizeKey error:nil] ||
        size.unsignedLongLongValue > 64ULL * 1024 * 1024)
      return nil;
    return [NSData dataWithContentsOfURL:it->second options:NSDataReadingMappedIfSafe error:nil];
  }

  bool readVTSSector(int vts, uint32_t sector, uint8_t *outSector) override {
    const auto &segs = ensureVOBSegments(vts);
    uint64_t current = 0;
    for (const auto &seg : segs) {
      if (sector < current + seg.sectorCount) {
        uint64_t offset = uint64_t(sector - current) * kDVDSectorSize;
        ssize_t n = pread(seg.fd, outSector, kDVDSectorSize, static_cast<off_t>(offset));
        return n == kDVDSectorSize;
      }
      current += seg.sectorCount;
    }
    return false;
  }

  uint32_t totalVTSSectors(int vts) override {
    const auto &segs = ensureVOBSegments(vts);
    uint64_t total = 0;
    for (const auto &seg : segs)
      total += seg.sectorCount;
    return static_cast<uint32_t>(std::min<uint64_t>(total, UINT32_MAX));
  }

  bool readMenuSector(int vts, uint32_t sector, uint8_t *outSector) override {
    const Segment &seg = ensureMenuSegment(vts);
    if (seg.fd < 0 || sector >= seg.sectorCount)
      return false;
    off_t offset = static_cast<off_t>(sector) * kDVDSectorSize;
    return pread(seg.fd, outSector, kDVDSectorSize, offset) == kDVDSectorSize;
  }

  uint32_t totalMenuSectors(int vts) override {
    return ensureMenuSegment(vts).sectorCount;
  }

private:
  struct Segment {
    int fd = -1;
    uint32_t sectorCount = 0;
  };

  explicit FolderDVDVolume(std::unordered_map<std::string, NSURL *> files)
      : files_(std::move(files)) {}

  static NSURL *findVideoTSFolder(NSURL *folder, NSFileManager *fm) {
    if ([[folder.lastPathComponent uppercaseString] isEqualToString:@"VIDEO_TS"]) {
      return folder;
    }
    NSArray<NSURL *> *items = [fm contentsOfDirectoryAtURL:folder
                                includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                                                   options:NSDirectoryEnumerationSkipsHiddenFiles
                                                     error:nil];
    for (NSURL *item in items) {
      if ([[item.lastPathComponent uppercaseString] isEqualToString:@"VIDEO_TS"]) {
        NSNumber *isDir = nil;
        if ([item getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil] && isDir.boolValue)
          return item;
      }
    }
    return nil;
  }

  const std::vector<Segment> &ensureVOBSegments(int vts) {
    auto it = vobSegments_.find(vts);
    if (it != vobSegments_.end())
      return it->second;
    std::vector<Segment> segs;
    for (int part = 1; part <= 9; ++part) {
      char name[32];
      snprintf(name, sizeof(name), "VTS_%02d_%d.VOB", vts, part);
      auto fileIt = files_.find(name);
      if (fileIt == files_.end())
        break;
      int fd = ::open(fileIt->second.fileSystemRepresentation, O_RDONLY);
      if (fd < 0)
        break;
      struct stat st {};
      if (fstat(fd, &st) != 0 || st.st_size < kDVDSectorSize) {
        ::close(fd);
        break;
      }
      Segment seg;
      seg.fd = fd;
      seg.sectorCount = static_cast<uint32_t>(st.st_size / kDVDSectorSize);
      segs.push_back(seg);
    }
    auto inserted = vobSegments_.emplace(vts, std::move(segs));
    return inserted.first->second;
  }

  const Segment &ensureMenuSegment(int vts) {
    auto it = menuSegments_.find(vts);
    if (it != menuSegments_.end())
      return it->second;
    Segment seg;
    auto fileIt = files_.find(menuVOBFileName(vts));
    if (fileIt != files_.end()) {
      int fd = ::open(fileIt->second.fileSystemRepresentation, O_RDONLY);
      if (fd >= 0) {
        struct stat st {};
        if (fstat(fd, &st) == 0 && st.st_size >= kDVDSectorSize) {
          seg.fd = fd;
          seg.sectorCount = static_cast<uint32_t>(st.st_size / kDVDSectorSize);
        } else {
          ::close(fd);
        }
      }
    }
    auto inserted = menuSegments_.emplace(vts, seg);
    return inserted.first->second;
  }

  std::unordered_map<std::string, NSURL *> files_;
  std::unordered_map<int, std::vector<Segment>> vobSegments_;
  std::unordered_map<int, Segment> menuSegments_;
};

class UDFDVDVolume : public DVDVolume {
public:
  static std::unique_ptr<UDFDVDVolume> open(NSURL *url) {
    struct udfread *udf = udfread_init();
    if (!udf)
      return nullptr;
    if (udfread_open(udf, url.fileSystemRepresentation) != 0) {
      udfread_close(udf);
      return nullptr;
    }

    std::string videoTSDir;
    struct udfread_dir *rootDir = udfread_opendir(udf, "/");
    if (rootDir) {
      struct udfread_dirent entry {};
      while (udfread_readdir(rootDir, &entry)) {
        if (entry.d_name && toUpperASCII(entry.d_name) == "VIDEO_TS") {
          videoTSDir = std::string("/") + entry.d_name;
          break;
        }
      }
      udfread_closedir(rootDir);
    }
    if (videoTSDir.empty()) {
      udfread_close(udf);
      return nullptr;
    }

    std::unordered_map<std::string, std::string> files;
    struct udfread_dir *vtsDir = udfread_opendir(udf, videoTSDir.c_str());
    if (vtsDir) {
      struct udfread_dirent entry {};
      while (udfread_readdir(vtsDir, &entry)) {
        if (entry.d_name) {
          files[toUpperASCII(entry.d_name)] = videoTSDir + "/" + entry.d_name;
        }
      }
      udfread_closedir(vtsDir);
    }
    if (files.find("VIDEO_TS.IFO") == files.end()) {
      udfread_close(udf);
      return nullptr;
    }
    return std::unique_ptr<UDFDVDVolume>(new UDFDVDVolume(udf, std::move(files)));
  }

  ~UDFDVDVolume() override {
    for (auto &kv : vobSegments_) {
      for (auto &seg : kv.second) {
        if (seg.file)
          udfread_file_close(seg.file);
      }
    }
    for (auto &kv : menuSegments_) {
      if (kv.second.file)
        udfread_file_close(kv.second.file);
    }
    if (udf_)
      udfread_close(udf_);
  }

  bool hasFile(const std::string &upperName) const override {
    return files_.find(upperName) != files_.end();
  }

  NSData *readFile(const std::string &upperName) const override {
    auto it = files_.find(upperName);
    if (it == files_.end())
      return nil;
    struct udfread_file *f = udfread_file_open(udf_, it->second.c_str());
    if (!f)
      return nil;
    int64_t size = udfread_file_size(f);
    if (size <= 0 || size > 64LL * 1024 * 1024) {
      udfread_file_close(f);
      return nil;
    }
    NSMutableData *data = [NSMutableData dataWithLength:static_cast<NSUInteger>(size)];
    uint8_t *dst = static_cast<uint8_t *>(data.mutableBytes);
    int64_t remaining = size;
    while (remaining > 0) {
      ssize_t n = udfread_file_read(f, dst, static_cast<size_t>(remaining));
      if (n <= 0) {
        udfread_file_close(f);
        return nil;
      }
      dst += n;
      remaining -= n;
    }
    udfread_file_close(f);
    return data;
  }

  bool readVTSSector(int vts, uint32_t sector, uint8_t *outSector) override {
    auto &segs = ensureVOBSegments(vts);
    uint64_t current = 0;
    for (auto &seg : segs) {
      if (sector < current + seg.sectorCount) {
        int64_t offset = static_cast<int64_t>(sector - current) * kDVDSectorSize;
        if (udfread_file_seek(seg.file, offset, SEEK_SET) != offset)
          return false;
        size_t got = 0;
        while (got < kDVDSectorSize) {
          ssize_t n = udfread_file_read(seg.file, outSector + got, kDVDSectorSize - got);
          if (n <= 0)
            return false;
          got += static_cast<size_t>(n);
        }
        return true;
      }
      current += seg.sectorCount;
    }
    return false;
  }

  uint32_t totalVTSSectors(int vts) override {
    const auto &segs = ensureVOBSegments(vts);
    uint64_t total = 0;
    for (const auto &seg : segs)
      total += seg.sectorCount;
    return static_cast<uint32_t>(std::min<uint64_t>(total, UINT32_MAX));
  }

  bool readMenuSector(int vts, uint32_t sector, uint8_t *outSector) override {
    Segment &seg = ensureMenuSegment(vts);
    if (!seg.file || sector >= seg.sectorCount)
      return false;
    int64_t offset = static_cast<int64_t>(sector) * kDVDSectorSize;
    if (udfread_file_seek(seg.file, offset, SEEK_SET) != offset)
      return false;
    size_t got = 0;
    while (got < kDVDSectorSize) {
      ssize_t n = udfread_file_read(seg.file, outSector + got, kDVDSectorSize - got);
      if (n <= 0)
        return false;
      got += static_cast<size_t>(n);
    }
    return true;
  }

  uint32_t totalMenuSectors(int vts) override {
    return ensureMenuSegment(vts).sectorCount;
  }

private:
  struct Segment {
    struct udfread_file *file = nullptr;
    uint32_t sectorCount = 0;
  };

  UDFDVDVolume(struct udfread *udf, std::unordered_map<std::string, std::string> files)
      : udf_(udf), files_(std::move(files)) {}

  std::vector<Segment> &ensureVOBSegments(int vts) {
    auto it = vobSegments_.find(vts);
    if (it != vobSegments_.end())
      return it->second;
    std::vector<Segment> segs;
    for (int part = 1; part <= 9; ++part) {
      char name[32];
      snprintf(name, sizeof(name), "VTS_%02d_%d.VOB", vts, part);
      auto fileIt = files_.find(name);
      if (fileIt == files_.end())
        break;
      struct udfread_file *f = udfread_file_open(udf_, fileIt->second.c_str());
      if (!f)
        break;
      int64_t sz = udfread_file_size(f);
      if (sz < kDVDSectorSize) {
        udfread_file_close(f);
        break;
      }
      Segment seg;
      seg.file = f;
      seg.sectorCount = static_cast<uint32_t>(sz / kDVDSectorSize);
      segs.push_back(seg);
    }
    auto inserted = vobSegments_.emplace(vts, std::move(segs));
    return inserted.first->second;
  }

  Segment &ensureMenuSegment(int vts) {
    auto it = menuSegments_.find(vts);
    if (it != menuSegments_.end())
      return it->second;
    Segment seg;
    auto fileIt = files_.find(menuVOBFileName(vts));
    if (fileIt != files_.end()) {
      struct udfread_file *f = udfread_file_open(udf_, fileIt->second.c_str());
      if (f) {
        int64_t sz = udfread_file_size(f);
        if (sz >= kDVDSectorSize) {
          seg.file = f;
          seg.sectorCount = static_cast<uint32_t>(sz / kDVDSectorSize);
        } else {
          udfread_file_close(f);
        }
      }
    }
    auto inserted = menuSegments_.emplace(vts, seg);
    return inserted.first->second;
  }

  struct udfread *udf_ = nullptr;
  std::unordered_map<std::string, std::string> files_;
  std::unordered_map<int, std::vector<Segment>> vobSegments_;
  std::unordered_map<int, Segment> menuSegments_;
};

// Pure ISO-9660 fallback when UDF is absent or unreadable
class ISO9660DVDVolume : public DVDVolume {
public:
  static std::unique_ptr<ISO9660DVDVolume> open(NSURL *url) {
    int fd = ::open(url.fileSystemRepresentation, O_RDONLY);
    if (fd < 0)
      return nullptr;

    uint8_t pvd[kDVDSectorSize];
    bool foundPVD = false;
    for (int sector = 16; sector < 32; ++sector) {
      if (pread(fd, pvd, kDVDSectorSize, off_t(sector) * kDVDSectorSize) != kDVDSectorSize)
        break;
      if (pvd[0] == 1 && memcmp(pvd + 1, "CD001", 5) == 0) {
        foundPVD = true;
        break;
      }
      if (pvd[0] == 255)
        break;
    }
    if (!foundPVD) {
      ::close(fd);
      return nullptr;
    }

    uint32_t rootExtent = read32LE(pvd + 156 + 2);
    uint32_t rootLength = read32LE(pvd + 156 + 10);
    std::vector<Entry> rootEntries;
    if (!readDir(fd, rootExtent, rootLength, rootEntries)) {
      ::close(fd);
      return nullptr;
    }

    Entry videoTSEntry {};
    bool foundVTS = false;
    for (const auto &e : rootEntries) {
      if (e.isDir && e.name == "VIDEO_TS") {
        videoTSEntry = e;
        foundVTS = true;
        break;
      }
    }
    if (!foundVTS) {
      ::close(fd);
      return nullptr;
    }

    std::vector<Entry> vtsEntries;
    if (!readDir(fd, videoTSEntry.extent, videoTSEntry.size, vtsEntries)) {
      ::close(fd);
      return nullptr;
    }

    std::unordered_map<std::string, Entry> files;
    for (const auto &e : vtsEntries) {
      if (!e.isDir)
        files[e.name] = e;
    }
    if (files.find("VIDEO_TS.IFO") == files.end()) {
      ::close(fd);
      return nullptr;
    }
    return std::unique_ptr<ISO9660DVDVolume>(new ISO9660DVDVolume(fd, std::move(files)));
  }

  ~ISO9660DVDVolume() override {
    if (fd_ >= 0)
      ::close(fd_);
  }

  bool hasFile(const std::string &upperName) const override {
    return files_.find(upperName) != files_.end();
  }

  NSData *readFile(const std::string &upperName) const override {
    auto it = files_.find(upperName);
    if (it == files_.end() || it->second.size == 0 || it->second.size > 64U * 1024 * 1024)
      return nil;
    NSMutableData *data = [NSMutableData dataWithLength:it->second.size];
    ssize_t n = pread(fd_, data.mutableBytes, it->second.size,
                      off_t(it->second.extent) * kDVDSectorSize);
    return n == static_cast<ssize_t>(it->second.size) ? data : nil;
  }

  bool readVTSSector(int vts, uint32_t sector, uint8_t *outSector) override {
    const auto &segs = ensureVOBSegments(vts);
    uint64_t current = 0;
    for (const auto &seg : segs) {
      if (sector < current + seg.sectorCount) {
        uint64_t absSector = seg.extent + (sector - current);
        ssize_t n = pread(fd_, outSector, kDVDSectorSize,
                          static_cast<off_t>(absSector * kDVDSectorSize));
        return n == kDVDSectorSize;
      }
      current += seg.sectorCount;
    }
    return false;
  }

  uint32_t totalVTSSectors(int vts) override {
    const auto &segs = ensureVOBSegments(vts);
    uint64_t total = 0;
    for (const auto &seg : segs)
      total += seg.sectorCount;
    return static_cast<uint32_t>(std::min<uint64_t>(total, UINT32_MAX));
  }

  bool readMenuSector(int vts, uint32_t sector, uint8_t *outSector) override {
    auto it = files_.find(menuVOBFileName(vts));
    if (it == files_.end() || sector >= it->second.size / kDVDSectorSize)
      return false;
    uint64_t absSector = uint64_t(it->second.extent) + sector;
    return pread(fd_, outSector, kDVDSectorSize,
                 static_cast<off_t>(absSector * kDVDSectorSize)) == kDVDSectorSize;
  }

  uint32_t totalMenuSectors(int vts) override {
    auto it = files_.find(menuVOBFileName(vts));
    if (it == files_.end())
      return 0;
    return it->second.size / kDVDSectorSize;
  }

private:
  struct Entry {
    std::string name;
    uint32_t extent = 0;
    uint32_t size = 0;
    bool isDir = false;
  };
  struct Segment {
    uint32_t extent = 0;
    uint32_t sectorCount = 0;
  };

  ISO9660DVDVolume(int fd, std::unordered_map<std::string, Entry> files)
      : fd_(fd), files_(std::move(files)) {}

  static bool readDir(int fd, uint32_t extent, uint32_t length, std::vector<Entry> &out) {
    if (length == 0 || length > 4U * 1024 * 1024)
      return false;
    std::vector<uint8_t> buf(length);
    if (pread(fd, buf.data(), length, off_t(extent) * kDVDSectorSize) != static_cast<ssize_t>(length))
      return false;
    size_t pos = 0;
    while (pos < length) {
      uint8_t recLen = buf[pos];
      if (recLen == 0) {
        pos = ((pos / kDVDSectorSize) + 1) * kDVDSectorSize;
        continue;
      }
      if (pos + recLen > length || recLen < 34)
        break;
      uint8_t flags = buf[pos + 25];
      uint8_t nameLen = buf[pos + 32];
      if (33 + nameLen <= recLen && nameLen > 0) {
        std::string raw(reinterpret_cast<const char *>(&buf[pos + 33]), nameLen);
        auto semi = raw.find(';');
        if (semi != std::string::npos)
          raw.resize(semi);
        if (!(nameLen == 1 && (raw[0] == 0 || raw[0] == 1))) {
          Entry e;
          e.name = toUpperASCII(raw);
          e.extent = read32LE(&buf[pos + 2]);
          e.size = read32LE(&buf[pos + 10]);
          e.isDir = (flags & 0x02) != 0;
          out.push_back(std::move(e));
        }
      }
      pos += recLen;
    }
    return true;
  }

  const std::vector<Segment> &ensureVOBSegments(int vts) {
    auto it = vobSegments_.find(vts);
    if (it != vobSegments_.end())
      return it->second;
    std::vector<Segment> segs;
    for (int part = 1; part <= 9; ++part) {
      char name[32];
      snprintf(name, sizeof(name), "VTS_%02d_%d.VOB", vts, part);
      auto fileIt = files_.find(name);
      if (fileIt == files_.end() || fileIt->second.size < kDVDSectorSize)
        break;
      Segment seg;
      seg.extent = fileIt->second.extent;
      seg.sectorCount = fileIt->second.size / kDVDSectorSize;
      segs.push_back(seg);
    }
    auto inserted = vobSegments_.emplace(vts, std::move(segs));
    return inserted.first->second;
  }

  int fd_ = -1;
  std::unordered_map<std::string, Entry> files_;
  std::unordered_map<int, std::vector<Segment>> vobSegments_;
};

// MARK: - Parsed IFO Structures

struct DVDAudioMeta {
  int streamNumber = 0; // 0..7 in PGC
  int mpegStreamID = 0; // 0x80+s, 0x88+s, 0xA0+s, 0x1C0+s
  NSString *language = nil;
  NSString *title = nil;
};

struct DVDSubpMeta {
  int streamNumber = 0; // 0..31 in VTS
  int mpegStreamID = 0; // 0x20+s
  NSString *language = nil;
  NSString *title = nil;
};

struct DVDCell {
  uint8_t cellNumber = 0; // 1-based PGC cell number
  uint32_t firstSector = 0;
  uint32_t lastSector = 0;
  uint64_t titleStart90k = 0;
  uint64_t duration90k = 0;
  bool inAngleBlock = false;
};

struct DVDParsedTitle {
  int titleNumber = 0; // 1-based global title number in VIDEO_TS.IFO
  int vts = 0;
  bool isMenu = false;
  int vtsTitleNumber = 0;
  int angle = 1;
  int angleCount = 1;
  int entryPGCN = 0;
  int aspectRatioCode = 0; // 0 = 4:3, 3 = 16:9
  int videoWidth = 720;
  int videoHeight = 480;
  uint64_t duration90k = 0;
  uint32_t tmapTMUSeconds = 0;
  std::vector<uint32_t> tmapSectors;
  std::vector<DVDCell> cells;
  std::vector<DVDAudioMeta> audioTracks;
  std::vector<DVDSubpMeta> subtitleTracks;
  NSData *subtitleExtradata = nil;
  NSArray<FFmpegChapterInfo *> *chapters = @[];
  DiscTitleDescriptor *descriptor = nil;
};

struct VOBUTiming {
  int64_t virtualByteStart = 0;
  int64_t virtualByteEnd = 0;
  uint32_t vobuStartPTS90k = 0;
  int64_t titleElapsedPTS90k = 0;
};

NSString *audioExtensionTitle(uint8_t codeExt) {
  switch (codeExt) {
    case 2: return @"Visually Impaired";
    case 3: return @"Director's Comments";
    case 4: return @"Alternate Director's Comments";
    default: return nil;
  }
}

NSString *subpExtensionTitle(uint8_t codeExt) {
  switch (codeExt) {
    case 2: return @"Large";
    case 3: return @"Children";
    case 5: return @"Closed Captions";
    case 6: return @"Large Closed Captions";
    case 7: return @"Children Closed Captions";
    case 9: return @"Forced";
    case 13: return @"Director's Comments";
    case 14: return @"Large Director's Comments";
    case 15: return @"Children Director's Comments";
    default: return nil;
  }
}

NSData *buildVobSubPaletteExtradata(const uint8_t *paletteBytes, int width, int height) {
  // DVD CLUT entries are 4-byte BE: 00 YY Cr Cb (studio-range BT.601)
  NSMutableString *str = [NSMutableString stringWithFormat:@"size: %dx%d\npalette: ", width, height];
  for (int i = 0; i < 16; ++i) {
    const uint8_t *entry = paletteBytes + i * 4;
    double y = static_cast<double>(entry[1]) - 16.0;
    double cr = static_cast<double>(entry[2]) - 128.0;
    double cb = static_cast<double>(entry[3]) - 128.0;
    auto clamp8 = [](double v) -> int {
      int iv = static_cast<int>(std::llround(v));
      return std::max(0, std::min(255, iv));
    };
    int r = clamp8(1.164383 * y + 1.596027 * cr);
    int g = clamp8(1.164383 * y - 0.391762 * cb - 0.812968 * cr);
    int b = clamp8(1.164383 * y + 2.017232 * cb);
    uint32_t rgb = (uint32_t(r) << 16) | (uint32_t(g) << 8) | uint32_t(b);
    [str appendFormat:@"%s%06x", i == 0 ? "" : ", ", rgb];
  }
  [str appendString:@"\n"];
  return [str dataUsingEncoding:NSUTF8StringEncoding];
}

bool parseTitleFromVTS(const uint8_t *ifo, size_t len, int globalTitleNum, int vts,
                       int vtsTTN, int selectedAngle, int globalAngleCount,
                       DVDParsedTitle &out) {
  if (len < 0x400 || memcmp(ifo, "DVDVIDEO-VTS", 12) != 0)
    return false;

  uint16_t videoAttr = read16BE(ifo + 0x200);
  int videoStd = (videoAttr >> 12) & 0x03; // 0 = NTSC, 1 = PAL
  int aspectCode = (videoAttr >> 10) & 0x03;
  int picSize = (videoAttr >> 2) & 0x03;
  int widths[4] = {720, 704, 352, 352};
  int ntscHeights[4] = {480, 480, 480, 240};
  int palHeights[4] = {576, 576, 576, 288};
  int width = widths[picSize];
  int height = (videoStd == 1) ? palHeights[picSize] : ntscHeights[picSize];

  uint32_t pgcitSector = read32BE(ifo + 0xCC);
  size_t pgcitOff = size_t(pgcitSector) * kDVDSectorSize;
  if (pgcitSector == 0 || pgcitOff + 8 > len)
    return false;
  const uint8_t *pgcit = ifo + pgcitOff;
  uint16_t nrPGC = read16BE(pgcit);
  if (pgcitOff + 8 + size_t(nrPGC) * 8 > len)
    return false;

  int entryPGCN = 0;
  uint32_t pgcOffset = 0;
  for (uint16_t i = 0; i < nrPGC; ++i) {
    const uint8_t *srp = pgcit + 8 + i * 8;
    uint8_t entryID = srp[0];
    if ((entryID & 0x7F) == vtsTTN) {
      if (entryPGCN == 0 || (entryID & 0x80) != 0) {
        entryPGCN = i + 1;
        pgcOffset = read32BE(srp + 4);
      }
      if ((entryID & 0x80) != 0)
        break;
    }
  }
  if (entryPGCN == 0 || pgcitOff + pgcOffset + 0xEC > len)
    return false;
  const uint8_t *pgc = pgcit + pgcOffset;
  size_t pgcAvail = len - (pgcitOff + pgcOffset);

  uint8_t nrPrograms = pgc[2];
  uint8_t nrCells = pgc[3];
  uint16_t progMapOff = read16BE(pgc + 0xE6);
  uint16_t cellPlaybackOff = read16BE(pgc + 0xE8);
  if (nrCells == 0 || cellPlaybackOff + size_t(nrCells) * 24 > pgcAvail)
    return false;

  std::vector<DVDCell> cells;
  std::unordered_map<uint8_t, size_t> cellNumToIndex;
  uint64_t cumulative90k = 0;
  for (uint8_t i = 0; i < nrCells;) {
    const uint8_t *cp = pgc + cellPlaybackOff + size_t(i) * 24;
    uint8_t flags = cp[0];
    uint8_t blockMode = (flags >> 6) & 0x03;
    uint8_t blockType = (flags >> 4) & 0x03;

    if (blockType == 1 && blockMode == 1) {
      // Angle block: collect contiguous cells until blockMode == 3 (last)
      uint8_t blockStart = i;
      uint8_t blockEnd = i;
      while (blockEnd + 1 < nrCells) {
        uint8_t nextFlags = pgc[cellPlaybackOff + size_t(blockEnd + 1) * 24];
        uint8_t nextMode = (nextFlags >> 6) & 0x03;
        if (nextMode == 2 || nextMode == 3) {
          ++blockEnd;
          if (nextMode == 3)
            break;
        } else {
          break;
        }
      }
      uint8_t blockLen = blockEnd - blockStart + 1;
      uint8_t pick = blockStart + static_cast<uint8_t>(std::min<int>(selectedAngle - 1, blockLen - 1));
      const uint8_t *pickedCP = pgc + cellPlaybackOff + size_t(pick) * 24;
      uint32_t firstSec = read32BE(pickedCP + 8);
      uint32_t lastSec = read32BE(pickedCP + 20);
      uint64_t dur90k = parseDVDBCDTime90k(pickedCP + 4);
      if (lastSec >= firstSec) {
        DVDCell c;
        c.cellNumber = pick + 1;
        c.firstSector = firstSec;
        c.lastSector = lastSec;
        c.titleStart90k = cumulative90k;
        c.duration90k = dur90k;
        c.inAngleBlock = true;
        cellNumToIndex[c.cellNumber] = cells.size();
        // Also map blockStart+1 so PTT pointing to first cell of angle block resolves
        cellNumToIndex[blockStart + 1] = cells.size();
        cells.push_back(c);
        cumulative90k += dur90k;
      }
      i = blockEnd + 1;
    } else {
      uint32_t firstSec = read32BE(cp + 8);
      uint32_t lastSec = read32BE(cp + 20);
      uint64_t dur90k = parseDVDBCDTime90k(cp + 4);
      if (lastSec >= firstSec) {
        DVDCell c;
        c.cellNumber = i + 1;
        c.firstSector = firstSec;
        c.lastSector = lastSec;
        c.titleStart90k = cumulative90k;
        c.duration90k = dur90k;
        c.inAngleBlock = false;
        cellNumToIndex[c.cellNumber] = cells.size();
        cells.push_back(c);
        cumulative90k += dur90k;
      }
      ++i;
    }
  }
  if (cells.empty())
    return false;

  uint64_t pgcDur90k = parseDVDBCDTime90k(pgc + 4);
  if (cumulative90k == 0)
    cumulative90k = pgcDur90k;

  uint16_t nrVTSAudio = std::min<uint16_t>(read16BE(ifo + 0x202), 8);
  std::vector<DVDAudioMeta> audioTracks;
  for (int i = 0; i < 8; ++i) {
    uint16_t ctrl = read16BE(pgc + 0x0C + i * 2);
    if ((ctrl & 0x8000) == 0)
      continue;
    if (i >= nrVTSAudio)
      continue;
    int s = (ctrl >> 8) & 0x07;
    const uint8_t *attr = ifo + 0x204 + i * 8;
    uint8_t codingMode = (attr[0] >> 5) & 0x07;
    int streamID = 0x80 + s;
    switch (codingMode) {
      case 0: streamID = 0x80 + s; break;  // AC-3
      case 2:
      case 3: streamID = 0x1C0 + s; break; // MPEG audio
      case 4: streamID = 0xA0 + s; break;  // LPCM
      case 6: streamID = 0x88 + s; break;  // DTS
      default: break;
    }
    DVDAudioMeta meta;
    meta.streamNumber = s;
    meta.mpegStreamID = streamID;
    meta.language = iso639_1ToCode(attr + 2);
    meta.title = audioExtensionTitle(attr[5]);
    audioTracks.push_back(meta);
  }

  uint16_t nrVTSSubp = std::min<uint16_t>(read16BE(ifo + 0x254), 32);
  std::vector<DVDSubpMeta> subpTracks;
  for (int i = 0; i < 32; ++i) {
    uint32_t ctrl = read32BE(pgc + 0x1C + i * 4);
    if ((ctrl & 0x80000000u) == 0)
      continue;
    if (i >= nrVTSSubp)
      continue;
    int s43 = (ctrl >> 24) & 0x1F;
    int sWide = (ctrl >> 16) & 0x1F;
    int s = (aspectCode == 3 && sWide != 0) ? sWide : s43;
    const uint8_t *attr = ifo + 0x256 + i * 6;
    DVDSubpMeta meta;
    meta.streamNumber = s;
    meta.mpegStreamID = 0x20 + s;
    meta.language = iso639_1ToCode(attr + 2);
    meta.title = subpExtensionTitle(attr[5]);
    subpTracks.push_back(meta);
  }

  // Chapters from VTS_PTT_SRPT
  NSMutableArray<FFmpegChapterInfo *> *chapters = [NSMutableArray array];
  uint32_t pttSector = read32BE(ifo + 0xC8);
  size_t pttOff = size_t(pttSector) * kDVDSectorSize;
  if (pttSector > 0 && pttOff + 8 <= len && progMapOff + nrPrograms <= pgcAvail) {
    const uint8_t *ptt = ifo + pttOff;
    uint16_t nrTTU = read16BE(ptt);
    uint32_t pttEnd = read32BE(ptt + 4) + 1;
    if (vtsTTN >= 1 && vtsTTN <= nrTTU &&
        pttOff + 8 + size_t(vtsTTN + (vtsTTN < nrTTU ? 1 : 0)) * 4 <= len) {
      uint32_t startOff = read32BE(ptt + 8 + size_t(vtsTTN - 1) * 4);
      uint32_t endOff = (vtsTTN < nrTTU) ? read32BE(ptt + 8 + size_t(vtsTTN) * 4) : pttEnd;
      if (startOff <= endOff && pttOff + endOff <= len) {
        std::vector<uint64_t> chapTimes;
        for (uint32_t off = startOff; off + 4 <= endOff; off += 4) {
          uint16_t pgcn = read16BE(ptt + off);
          uint16_t pgn = read16BE(ptt + off + 2);
          if (pgcn == entryPGCN && pgn >= 1 && pgn <= nrPrograms) {
            uint8_t cellNum = pgc[progMapOff + pgn - 1];
            auto it = cellNumToIndex.find(cellNum);
            if (it != cellNumToIndex.end())
              chapTimes.push_back(cells[it->second].titleStart90k);
          }
        }
        std::sort(chapTimes.begin(), chapTimes.end());
        chapTimes.erase(std::unique(chapTimes.begin(), chapTimes.end()), chapTimes.end());
        for (size_t i = 0; i < chapTimes.size(); ++i) {
          FFmpegChapterInfo *ch = [FFmpegChapterInfo new];
          ch.chapterID = static_cast<int64_t>(i + 1);
          ch.startTime = static_cast<double>(chapTimes[i]) / kDVDTimeBase;
          ch.title = [NSString stringWithFormat:@"Chapter %zu", i + 1];
          [chapters addObject:ch];
        }
      }
    }
  }

  // Time map from VTS_TMAPT (offset 0xD4)
  uint32_t tmapTMU = 0;
  std::vector<uint32_t> tmapSectors;
  uint32_t tmaptSector = read32BE(ifo + 0xD4);
  size_t tmaptOff = size_t(tmaptSector) * kDVDSectorSize;
  if (tmaptSector > 0 && tmaptOff + 8 <= len) {
    const uint8_t *tmapt = ifo + tmaptOff;
    uint16_t nrTmaps = read16BE(tmapt);
    if (entryPGCN >= 1 && entryPGCN <= nrTmaps &&
        tmaptOff + 8 + size_t(entryPGCN) * 4 <= len) {
      uint32_t tmapOff = read32BE(tmapt + 8 + size_t(entryPGCN - 1) * 4);
      if (tmapOff > 0 && tmaptOff + tmapOff + 4 <= len) {
        const uint8_t *tmap = tmapt + tmapOff;
        tmapTMU = tmap[0];
        uint16_t nrEntries = read16BE(tmap + 2);
        if (tmapTMU > 0 && tmaptOff + tmapOff + 4 + size_t(nrEntries) * 4 <= len) {
          tmapSectors.reserve(nrEntries);
          for (uint16_t k = 0; k < nrEntries; ++k) {
            uint32_t entry = read32BE(tmap + 4 + size_t(k) * 4);
            tmapSectors.push_back(entry & 0x7FFFFFFFu);
          }
        }
      }
    }
  }

  NSString *titleName = [NSString stringWithFormat:@"Title %d", globalTitleNum];
  NSString *identifier = selectedAngle == 1
      ? titleName
      : [NSString stringWithFormat:@"%@#%d", titleName, selectedAngle];
  double duration = static_cast<double>(cumulative90k) / kDVDTimeBase;

  out.titleNumber = globalTitleNum;
  out.vts = vts;
  out.vtsTitleNumber = vtsTTN;
  out.angle = selectedAngle;
  out.angleCount = std::max(1, globalAngleCount);
  out.entryPGCN = entryPGCN;
  out.aspectRatioCode = aspectCode;
  out.videoWidth = width;
  out.videoHeight = height;
  out.duration90k = cumulative90k;
  out.tmapTMUSeconds = tmapTMU;
  out.tmapSectors = std::move(tmapSectors);
  out.cells = std::move(cells);
  out.audioTracks = std::move(audioTracks);
  out.subtitleTracks = std::move(subpTracks);
  out.subtitleExtradata = buildVobSubPaletteExtradata(pgc + 0xA4, width, height);
  out.chapters = chapters;
  out.descriptor = [[DiscTitleDescriptor alloc] initWithIdentifier:identifier
                                             titleName:titleName
                                                 duration:duration
                                                    angle:selectedAngle];
  return true;
}

bool parseNAVPack(const uint8_t *sector, uint32_t &vobuStartPTS, uint32_t &vobuEndPTS,
                  uint32_t &vobuEA, uint64_t &cellElapsed90k, uint16_t &smlCategory,
                  uint32_t &ilvuEA, uint32_t &ilvuSA) {
  // Pack header: 00 00 01 BA; PCI: 00 00 01 BF ... sub 0x00; DSI: 00 00 01 BF ... sub 0x01
  if (sector[0] != 0x00 || sector[1] != 0x00 || sector[2] != 0x01 || sector[3] != 0xBA)
    return false;
  if (sector[0x26] != 0x00 || sector[0x27] != 0x00 || sector[0x28] != 0x01 ||
      sector[0x29] != 0xBF || sector[0x2C] != 0x00)
    return false;
  if (sector[0x400] != 0x00 || sector[0x401] != 0x00 || sector[0x402] != 0x01 ||
      sector[0x403] != 0xBF || sector[0x406] != 0x01)
    return false;

  vobuStartPTS = read32BE(sector + 0x039);
  vobuEndPTS = read32BE(sector + 0x03D);
  vobuEA = read32BE(sector + 0x40F);
  if (vobuStartPTS == 0 && vobuEndPTS == 0 && vobuEA == 0)
    return false;
  cellElapsed90k = parseDVDBCDTime90k(sector + 0x423);
  smlCategory = read16BE(sector + 0x427);
  ilvuEA = read32BE(sector + 0x429);
  ilvuSA = read32BE(sector + 0x42D);
  return true;
}

}

// MARK: - DVDVideoSession

@interface DVDVideoSession ()
@property(nonatomic, readwrite) NSArray<DiscTitleDescriptor *> *titles;
@property(nonatomic, readwrite) DiscTitleDescriptor *selectedTitle;
@property(nonatomic, readwrite) NSArray<FFmpegChapterInfo *> *chapters;
@property(nonatomic, readwrite) BOOL supportsDiscMenu;
@end

@implementation DVDVideoSession {
  std::unique_ptr<DVDVolume> _volume;
  std::vector<DVDParsedTitle> _parsedTitles;
  size_t _selectedIndex;

  size_t _cellIndex;
  uint32_t _currentSector;
  uint32_t _vobuRemainingSectors;
  uint32_t _nextVOBUSector;
  uint32_t _ilvuEndSector;
  uint8_t _sectorBuffer[kDVDSectorSize];
  size_t _sectorBufferOffset;
  size_t _sectorBufferLength;
  int64_t _virtualPos;
  int64_t _titleElapsedPTS90k;
  std::deque<VOBUTiming> _vobuTimings;
}

+ (BOOL)isDVDImageURL:(NSURL *)url {
  NSNumber *isReg = nil;
  if (![url getResourceValue:&isReg forKey:NSURLIsRegularFileKey error:nil] || !isReg.boolValue)
    return NO;
  NSString *ext = url.pathExtension.lowercaseString;
  if (![ext isEqualToString:@"iso"] && ![ext isEqualToString:@"img"])
    return NO;

  int fd = ::open(url.fileSystemRepresentation, O_RDONLY);
  if (fd < 0)
    return NO;
  uint8_t sec[kDVDSectorSize];
  bool looksLikeDisc = false;
  for (int s = 16; s < 24; ++s) {
    if (pread(fd, sec, kDVDSectorSize, off_t(s) * kDVDSectorSize) != kDVDSectorSize)
      break;
    if ((sec[0] == 1 && memcmp(sec + 1, "CD001", 5) == 0) ||
        memcmp(sec + 1, "BEA01", 5) == 0 ||
        memcmp(sec + 1, "NSR02", 5) == 0 ||
        memcmp(sec + 1, "NSR03", 5) == 0) {
      looksLikeDisc = true;
      break;
    }
  }
  ::close(fd);
  return looksLikeDisc;
}

+ (nullable instancetype)openURL:(NSURL *)url
                      titleID:(nullable NSString *)titleID
                           error:(NSError **)error {
  std::unique_ptr<DVDVolume> volume;
  NSNumber *isDir = nil;
  [url getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil];
  if (isDir.boolValue) {
    volume = FolderDVDVolume::open(url);
  } else {
    volume = UDFDVDVolume::open(url);
    if (!volume)
      volume = ISO9660DVDVolume::open(url);
  }
  if (!volume)
    return nil;

  NSData *vmgData = volume->readFile("VIDEO_TS.IFO");
  const uint8_t *vmg = static_cast<const uint8_t *>(vmgData.bytes);
  size_t vmgLen = vmgData.length;
  if (vmgLen < 0x100 || memcmp(vmg, "DVDVIDEO-VMG", 12) != 0) {
    if (error) {
      *error = [NSError errorWithDomain:@"DVDVideo"
                                   code:1001
                               userInfo:@{NSLocalizedDescriptionKey : @"Invalid VIDEO_TS.IFO"}];
    }
    return nil;
  }

  uint32_t ttSrptSector = read32BE(vmg + 0xC4);
  size_t ttSrptOff = size_t(ttSrptSector) * kDVDSectorSize;
  if (ttSrptSector == 0 || ttSrptOff + 8 > vmgLen)
    return nil;
  // The format allows 99 titles of 9 angles; more would only be a crafted disc wasting time and memory.
  uint16_t nrTitles = std::min<uint16_t>(read16BE(vmg + ttSrptOff), 99);
  if (ttSrptOff + 8 + size_t(nrTitles) * 12 > vmgLen)
    return nil;

  std::unordered_map<int, NSData *> vtsCache;
  std::vector<DVDParsedTitle> allTitles;
  for (uint16_t i = 0; i < nrTitles; ++i) {
    const uint8_t *entry = vmg + ttSrptOff + 8 + size_t(i) * 12;
    int angles = std::clamp<int>(entry[1], 1, 9);
    int vts = entry[6];
    int vtsTTN = entry[7];
    if (vts < 1 || vts > 99 || vtsTTN < 1)
      continue;

    auto cacheIt = vtsCache.find(vts);
    NSData *vtsData = nil;
    if (cacheIt != vtsCache.end()) {
      vtsData = cacheIt->second;
    } else {
      char ifoName[32];
      snprintf(ifoName, sizeof(ifoName), "VTS_%02d_0.IFO", vts);
      vtsData = volume->readFile(ifoName);
      vtsCache[vts] = vtsData;
    }
    if (!vtsData)
      continue;

    uint32_t vtsSectors = volume->totalVTSSectors(vts);
    if (vtsSectors == 0)
      continue;

    for (int angle = 1; angle <= angles; ++angle) {
      DVDParsedTitle parsed;
      if (parseTitleFromVTS(static_cast<const uint8_t *>(vtsData.bytes), vtsData.length,
                            i + 1, vts, vtsTTN, angle, angles, parsed)) {
        std::vector<DVDCell> validCells;
        uint64_t validDuration90k = 0;
        for (auto cell : parsed.cells) {
          if (cell.firstSector >= vtsSectors)
            continue;
          cell.lastSector = std::min(cell.lastSector, vtsSectors - 1);
          cell.titleStart90k = validDuration90k;
          validDuration90k += cell.duration90k;
          validCells.push_back(cell);
        }
        if (validCells.empty())
          continue;
        if (validCells.size() != parsed.cells.size()) {
          parsed.cells = std::move(validCells);
          parsed.duration90k = validDuration90k;
          parsed.descriptor = [[DiscTitleDescriptor alloc]
              initWithIdentifier:parsed.descriptor.identifier
                    titleName:parsed.descriptor.titleName
                        duration:static_cast<double>(validDuration90k) / kDVDTimeBase
                           angle:parsed.angle];
        }
        allTitles.push_back(std::move(parsed));
      }
    }
  }

  if (allTitles.empty())
    return nil;

  // Filter short titles (< 10 s) when a longer one exists, unless explicitly selected.
  double maxDuration = 0;
  for (const auto &t : allTitles)
    maxDuration = std::max(maxDuration, t.descriptor.duration);
  if (maxDuration >= 10.0) {
    std::vector<DVDParsedTitle> filtered;
    for (auto &t : allTitles) {
      BOOL explicitMatch = titleID &&
          [t.descriptor.identifier caseInsensitiveCompare:titleID] == NSOrderedSame;
      if (t.descriptor.duration >= 10.0 || explicitMatch)
        filtered.push_back(std::move(t));
    }
    if (!filtered.empty())
      allTitles = std::move(filtered);
  }

  size_t selectedIdx = 0;
  bool foundExplicit = false;
  if (titleID) {
    for (size_t i = 0; i < allTitles.size(); ++i) {
      if ([allTitles[i].descriptor.identifier caseInsensitiveCompare:titleID] == NSOrderedSame) {
        selectedIdx = i;
        foundExplicit = true;
        break;
      }
    }
  }
  if (!foundExplicit) {
    double bestDur = -1.0;
    for (size_t i = 0; i < allTitles.size(); ++i) {
      if (allTitles[i].angle == 1 && allTitles[i].descriptor.duration > bestDur) {
        bestDur = allTitles[i].descriptor.duration;
        selectedIdx = i;
      }
    }
  }

  NSMutableArray<DiscTitleDescriptor *> *descriptors = [NSMutableArray arrayWithCapacity:allTitles.size()];
  for (const auto &t : allTitles)
    [descriptors addObject:t.descriptor];

  BOOL hasMenuVOB = volume->totalMenuSectors(0) > 0;
  if (!hasMenuVOB) {
    for (const auto &t : allTitles) {
      if (volume->totalMenuSectors(t.vts) > 0) {
        hasMenuVOB = YES;
        break;
      }
    }
  }

  // Synthetic menu cell titleID: "menu:<vts>:<firstSector>:<lastSector>".
  if ([titleID hasPrefix:@"menu:"]) {
    NSArray<NSString *> *parts = [titleID componentsSeparatedByString:@":"];
    if (parts.count == 4) {
      int menuVTS = parts[1].intValue;
      uint32_t firstSec = static_cast<uint32_t>(parts[2].longLongValue);
      uint32_t lastSec = static_cast<uint32_t>(parts[3].longLongValue);
      uint32_t menuSectors = volume->totalMenuSectors(menuVTS);
      if (menuSectors > 0 && firstSec < menuSectors) {
        lastSec = std::min(lastSec, menuSectors - 1);
        if (lastSec >= firstSec) {
          DVDParsedTitle menuTitle;
          menuTitle.vts = menuVTS;
          menuTitle.isMenu = true;
          menuTitle.angle = 1;
          menuTitle.angleCount = 1;
          menuTitle.aspectRatioCode = 0;
          menuTitle.videoWidth = 720;
          menuTitle.videoHeight = 480;

          NSData *menuIFO = vmgData;
          if (menuVTS > 0) {
            char ifoName[32];
            snprintf(ifoName, sizeof(ifoName), "VTS_%02d_0.IFO", menuVTS);
            menuIFO = volume->readFile(ifoName) ?: vmgData;
          }
          if (menuIFO.length >= 0x102) {
            uint16_t mattr = read16BE(static_cast<const uint8_t *>(menuIFO.bytes) + 0x100);
            int videoStd = (mattr >> 12) & 0x03;
            menuTitle.aspectRatioCode = (mattr >> 10) & 0x03;
            menuTitle.videoHeight = (videoStd == 1) ? 576 : 480;
          }

          uint64_t menuDur90k = 0;
          uint8_t navSec[kDVDSectorSize];
          uint32_t s = firstSec;
          for (int hops = 0; hops < 256 && s <= lastSec; ++hops) {
            if (!volume->readMenuSector(menuVTS, s, navSec))
              break;
            uint32_t sp = 0, ep = 0, ea = 0, iea = 0, isa = 0;
            uint64_t ce = 0;
            uint16_t cat = 0;
            if (!parseNAVPack(navSec, sp, ep, ea, ce, cat, iea, isa))
              break;
            if (ep > sp && (ep - sp) < 10 * kDVDTimeBase)
              menuDur90k += (ep - sp);
            if (ea >= lastSec - s)
              break;
            s += ea + 1;
          }
          if (menuDur90k == 0)
            menuDur90k = 30 * kDVDTimeBase;

          DVDCell mc;
          mc.cellNumber = 1;
          mc.firstSector = firstSec;
          mc.lastSector = lastSec;
          mc.titleStart90k = 0;
          mc.duration90k = menuDur90k;
          menuTitle.cells.push_back(mc);
          menuTitle.duration90k = mc.duration90k;
          menuTitle.descriptor = [[DiscTitleDescriptor alloc] initWithIdentifier:titleID
                                                           titleName:titleID
                                                               duration:static_cast<double>(menuDur90k) / kDVDTimeBase
                                                                  angle:1];
          allTitles.push_back(std::move(menuTitle));
          selectedIdx = allTitles.size() - 1;
        }
      }
    }
  }

  DVDVideoSession *session = [[DVDVideoSession alloc] init];
  session->_volume = std::move(volume);
  session->_parsedTitles = std::move(allTitles);
  session->_selectedIndex = selectedIdx;
  session.titles = descriptors;
  session.selectedTitle = session->_parsedTitles[selectedIdx].descriptor;
  session.chapters = session->_parsedTitles[selectedIdx].chapters;
  session.supportsDiscMenu = hasMenuVOB;
  [session resetStreamToCell:0 sector:session->_parsedTitles[selectedIdx].cells[0].firstSector
            titleElapsed90k:0 virtualPos:0];
  return session;
}

- (void)resetStreamToCell:(size_t)cellIndex
                   sector:(uint32_t)sector
          titleElapsed90k:(int64_t)elapsed90k
               virtualPos:(int64_t)virtualPos {
  _cellIndex = cellIndex;
  _currentSector = sector;
  _vobuRemainingSectors = 0;
  _nextVOBUSector = 0;
  _ilvuEndSector = 0;
  _sectorBufferOffset = 0;
  _sectorBufferLength = 0;
  _virtualPos = virtualPos;
  _titleElapsedPTS90k = elapsed90k;
  _vobuTimings.clear();
}

- (bool)advanceToNextCell {
  const auto &cells = _parsedTitles[_selectedIndex].cells;
  if (_cellIndex + 1 >= cells.size())
    return false;
  ++_cellIndex;
  _currentSector = cells[_cellIndex].firstSector;
  _vobuRemainingSectors = 0;
  _nextVOBUSector = 0;
  _ilvuEndSector = 0;
  return true;
}

- (int)readBytes:(uint8_t *)buffer maxLength:(int)length {
  if (!_volume || length <= 0)
    return AVERROR_EOF;

  const auto &title = _parsedTitles[_selectedIndex];
  const auto &cells = title.cells;
  int totalCopied = 0;

  while (totalCopied < length) {
    if (_sectorBufferOffset < _sectorBufferLength) {
      int avail = static_cast<int>(_sectorBufferLength - _sectorBufferOffset);
      int toCopy = std::min(avail, length - totalCopied);
      memcpy(buffer + totalCopied, _sectorBuffer + _sectorBufferOffset, toCopy);
      _sectorBufferOffset += toCopy;
      totalCopied += toCopy;
      _virtualPos += toCopy;
      continue;
    }

    if (_cellIndex >= cells.size())
      break;

    const DVDCell &cell = cells[_cellIndex];
    if (_vobuRemainingSectors == 0) {
      if (_nextVOBUSector != 0) {
        _currentSector = _nextVOBUSector;
        _nextVOBUSector = 0;
      }
      if (_currentSector > cell.lastSector) {
        if (![self advanceToNextCell])
          break;
        continue;
      }
    }

    bool ok = title.isMenu
        ? _volume->readMenuSector(title.vts, _currentSector, _sectorBuffer)
        : _volume->readVTSSector(title.vts, _currentSector, _sectorBuffer);
    if (!ok) {
      uint32_t available = title.isMenu ? _volume->totalMenuSectors(title.vts)
                                        : _volume->totalVTSSectors(title.vts);
      // A failed read inside the file is reported, not taken for the end of the cell; a retry resumes here.
      if (_currentSector < available)
        return totalCopied > 0 ? totalCopied : AVERROR(EIO);
      if (![self advanceToNextCell])
        break;
      _titleElapsedPTS90k = static_cast<int64_t>(cells[_cellIndex].titleStart90k);
      continue;
    }

    uint32_t vobuStartPTS = 0, vobuEndPTS = 0, vobuEA = 0, ilvuEA = 0, ilvuSA = 0;
    uint64_t cellElapsed = 0;
    uint16_t smlCategory = 0;
    if (_vobuRemainingSectors == 0 &&
        parseNAVPack(_sectorBuffer, vobuStartPTS, vobuEndPTS, vobuEA, cellElapsed,
                     smlCategory, ilvuEA, ilvuSA)) {
      uint32_t navSector = _currentSector;
      uint32_t maxRemain = cell.lastSector - navSector;
      // An end address of 0 is a VOBU holding only its NAV pack.
      uint32_t payloadSectors = std::min(vobuEA, maxRemain);
      uint32_t nextSec = navSector + payloadSectors + 1;

      // Bit 14 marks an interleaved unit; bit 15 marks the units before one.
      if ((smlCategory & 0x4000u) && ilvuEA > 0 && ilvuEA != 0xFFFFFFFFu) {
        _ilvuEndSector = navSector + ilvuEA;
      }
      if (cell.inAngleBlock && _ilvuEndSector > 0 &&
          navSector + payloadSectors >= _ilvuEndSector &&
          ilvuSA > 0 && ilvuSA != 0xFFFFFFFFu) {
        nextSec = static_cast<uint32_t>(
            std::min<uint64_t>(uint64_t(navSector) + ilvuSA, uint64_t(cell.lastSector) + 1));
        _ilvuEndSector = 0;
      }

      VOBUTiming timing;
      timing.virtualByteStart = _virtualPos;
      timing.virtualByteEnd = _virtualPos + int64_t(payloadSectors) * kDVDSectorSize;
      timing.vobuStartPTS90k = vobuStartPTS;
      timing.titleElapsedPTS90k = _titleElapsedPTS90k;
      _vobuTimings.push_back(timing);
      if (_vobuTimings.size() > 4096)
        _vobuTimings.pop_front();

      if (vobuEndPTS > vobuStartPTS && (vobuEndPTS - vobuStartPTS) < 10 * kDVDTimeBase)
        _titleElapsedPTS90k += (vobuEndPTS - vobuStartPTS);

      _vobuRemainingSectors = payloadSectors;
      _nextVOBUSector = nextSec;
      ++_currentSector;
      // Do not emit the NAV pack sector itself.
      continue;
    }

    if (_vobuRemainingSectors > 0)
      --_vobuRemainingSectors;
    ++_currentSector;
    _sectorBufferOffset = 0;
    _sectorBufferLength = kDVDSectorSize;
  }

  return totalCopied > 0 ? totalCopied : AVERROR_EOF;
}

- (BOOL)seekToTime:(double)seconds nextVirtualPos:(int64_t)virtualPos {
  if (!_volume || _parsedTitles.empty())
    return NO;

  const auto &title = _parsedTitles[_selectedIndex];
  const auto &cells = title.cells;
  double clamped = std::max(0.0, std::min(seconds, title.descriptor.duration));
  uint64_t target90k = static_cast<uint64_t>(std::llround(clamped * kDVDTimeBase));

  size_t targetCellIdx = 0;
  for (size_t i = 0; i < cells.size(); ++i) {
    if (target90k >= cells[i].titleStart90k)
      targetCellIdx = i;
    else
      break;
  }
  const DVDCell &targetCell = cells[targetCellIdx];
  uint32_t targetSector = targetCell.firstSector;
  bool usedTMAPT = false;

  // Use VTS_TMAPT when available and not seeking into a non-angle-1 angle block
  if (title.tmapTMUSeconds > 0 && !title.tmapSectors.empty() &&
      !(targetCell.inAngleBlock && title.angle > 1)) {
    size_t idx = clamped >= title.tmapTMUSeconds
        ? static_cast<size_t>(clamped / title.tmapTMUSeconds) - 1
        : 0;
    if (clamped < title.tmapTMUSeconds) {
      targetSector = cells[0].firstSector;
      targetCellIdx = 0;
      usedTMAPT = true;
    } else if (idx < title.tmapSectors.size()) {
      uint32_t mapped = title.tmapSectors[idx];
      for (size_t i = 0; i < cells.size(); ++i) {
        if (mapped >= cells[i].firstSector && mapped <= cells[i].lastSector) {
          targetCellIdx = i;
          targetSector = mapped;
          usedTMAPT = true;
          break;
        }
      }
    }
  }

  // Interpolate within cell if TMAPT was unavailable or in an alternate angle
  if (!usedTMAPT && targetCell.duration90k > 0 && targetCell.lastSector > targetCell.firstSector) {
    double frac = static_cast<double>(target90k - targetCell.titleStart90k) /
                  static_cast<double>(targetCell.duration90k);
    frac = std::max(0.0, std::min(1.0, frac));
    uint32_t span = targetCell.lastSector - targetCell.firstSector;
    targetSector = targetCell.firstSector + static_cast<uint32_t>(frac * span);
  }

  const DVDCell &resolvedCell = cells[targetCellIdx];
  uint32_t navSector = resolvedCell.firstSector;
  uint64_t navElapsed = 0;
  uint8_t sec[kDVDSectorSize];
  uint32_t scanStart = targetSector > resolvedCell.firstSector ? targetSector : resolvedCell.firstSector;
  uint32_t scanLimit = std::min<uint32_t>(resolvedCell.lastSector, scanStart + 2048);
  bool foundNav = false;
  for (uint32_t s = scanStart; s <= scanLimit; ++s) {
    bool ok = title.isMenu
        ? _volume->readMenuSector(title.vts, s, sec)
        : _volume->readVTSSector(title.vts, s, sec);
    if (!ok)
      break;
    uint32_t sp, ep, ea, iea, isa;
    uint64_t ce;
    uint16_t cat;
    if (parseNAVPack(sec, sp, ep, ea, ce, cat, iea, isa)) {
      navSector = s;
      navElapsed = ce;
      foundNav = true;
      break;
    }
  }
  if (!foundNav) {
    navSector = resolvedCell.firstSector;
    navElapsed = 0;
  }

  int64_t newTitleElapsed = static_cast<int64_t>(resolvedCell.titleStart90k + navElapsed);
  [self resetStreamToCell:targetCellIdx sector:navSector
          titleElapsed90k:newTitleElapsed virtualPos:virtualPos];
  return YES;
}

- (void)rebasePacket:(struct AVPacket *)packet stream:(const struct AVStream *)stream {
  if (!packet || !stream || _vobuTimings.empty())
    return;

  const VOBUTiming *matched = &_vobuTimings.back();
  if (packet->pos >= 0) {
    for (auto it = _vobuTimings.rbegin(); it != _vobuTimings.rend(); ++it) {
      if (packet->pos >= it->virtualByteStart && packet->pos < it->virtualByteEnd) {
        matched = &(*it);
        break;
      }
    }
  }

  int64_t shift90k = matched->titleElapsedPTS90k - static_cast<int64_t>(matched->vobuStartPTS90k);
  int64_t shiftStream = av_rescale_q(shift90k, (AVRational){1, kDVDTimeBase}, stream->time_base);
  if (packet->pts != AV_NOPTS_VALUE)
    packet->pts = av_sat_add64(packet->pts, shiftStream);
  if (packet->dts != AV_NOPTS_VALUE)
    packet->dts = av_sat_add64(packet->dts, shiftStream);
}

- (void)applyMetadataToFormatContext:(struct AVFormatContext *)ctx {
  if (!ctx || _parsedTitles.empty())
    return;
  const auto &title = _parsedTitles[_selectedIndex];

  // Ensure every active PGC audio and subtitle stream exists in ctx so it appears in menus at t=0.
  auto findStreamByID = [&](int mpegID) -> AVStream * {
    for (unsigned i = 0; i < ctx->nb_streams; ++i) {
      if (ctx->streams[i]->id == mpegID)
        return ctx->streams[i];
    }
    return nullptr;
  };

  for (const auto &audio : title.audioTracks) {
    AVStream *st = findStreamByID(audio.mpegStreamID);
    if (!st) {
      st = avformat_new_stream(ctx, nullptr);
      if (!st)
        continue;
      st->id = audio.mpegStreamID;
      st->time_base = (AVRational){1, kDVDTimeBase};
      st->codecpar->codec_type = AVMEDIA_TYPE_AUDIO;
      if (audio.mpegStreamID >= 0x1C0)
        st->codecpar->codec_id = AV_CODEC_ID_MP2;
      else if (audio.mpegStreamID >= 0xA0)
        st->codecpar->codec_id = AV_CODEC_ID_PCM_DVD;
      else if (audio.mpegStreamID >= 0x88)
        st->codecpar->codec_id = AV_CODEC_ID_DTS;
      else
        st->codecpar->codec_id = AV_CODEC_ID_AC3;
      st->codecpar->sample_rate = 48000;
      av_channel_layout_default(&st->codecpar->ch_layout, 2);
    }
    if (audio.language)
      av_dict_set(&st->metadata, "language", audio.language.UTF8String, 0);
    if (audio.title)
      av_dict_set(&st->metadata, "title", audio.title.UTF8String, 0);
  }

  for (const auto &sub : title.subtitleTracks) {
    AVStream *st = findStreamByID(sub.mpegStreamID);
    if (!st) {
      st = avformat_new_stream(ctx, nullptr);
      if (!st)
        continue;
      st->id = sub.mpegStreamID;
      st->time_base = (AVRational){1, kDVDTimeBase};
      st->codecpar->codec_type = AVMEDIA_TYPE_SUBTITLE;
      st->codecpar->codec_id = AV_CODEC_ID_DVD_SUBTITLE;
    }
    if (sub.language)
      av_dict_set(&st->metadata, "language", sub.language.UTF8String, 0);
    if (sub.title)
      av_dict_set(&st->metadata, "title", sub.title.UTF8String, 0);
  }

  for (unsigned i = 0; i < ctx->nb_streams; ++i) {
    AVStream *st = ctx->streams[i];
    if (st->codecpar->codec_id == AV_CODEC_ID_DVD_SUBTITLE) {
      if (st->codecpar->width <= 0)
        st->codecpar->width = title.videoWidth;
      if (st->codecpar->height <= 0)
        st->codecpar->height = title.videoHeight;
      if (title.subtitleExtradata.length > 0 && !st->codecpar->extradata) {
        st->codecpar->extradata = static_cast<uint8_t *>(
            av_mallocz(title.subtitleExtradata.length + AV_INPUT_BUFFER_PADDING_SIZE));
        if (st->codecpar->extradata) {
          memcpy(st->codecpar->extradata, title.subtitleExtradata.bytes,
                 title.subtitleExtradata.length);
          st->codecpar->extradata_size = static_cast<int>(title.subtitleExtradata.length);
        }
      }
    }
  }
}

- (void)sampleAspectRatioForWidth:(int)width
                            height:(int)height
                            outNum:(int32_t *)outNum
                            outDen:(int32_t *)outDen {
  if (_parsedTitles.empty() || width <= 0 || height <= 0)
    return;
  int code = _parsedTitles[_selectedIndex].aspectRatioCode;
  int darNum = (code == 3) ? 16 : (code == 0 ? 4 : 0);
  int darDen = (code == 3) ? 9 : (code == 0 ? 3 : 0);
  if (darNum <= 0 || darDen <= 0)
    return;
  uint32_t num = static_cast<uint32_t>(darNum) * static_cast<uint32_t>(height);
  uint32_t den = static_cast<uint32_t>(darDen) * static_cast<uint32_t>(width);
  uint32_t g = gcd32(num, den);
  if (outNum) *outNum = static_cast<int32_t>(num / g);
  if (outDen) *outDen = static_cast<int32_t>(den / g);
}

- (void)close {
  _volume.reset();
  _parsedTitles.clear();
  _vobuTimings.clear();
}

@end
