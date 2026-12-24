// Clean-room disc access. See docs/clean-room-dvd-navigation.md.
#import "DVDMenuDisc.h"

#include <algorithm>
#include <cctype>
#include <cstring>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <unordered_map>


// libudfread C API (linked via -ludfread, as in DVDVideo.mm).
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

namespace vidcore::dvdmenu {
namespace {

constexpr uint32_t kSectorSize = 2048;

uint32_t read32LE(const uint8_t *p) {
  return uint32_t(p[0]) | (uint32_t(p[1]) << 8) | (uint32_t(p[2]) << 16) | (uint32_t(p[3]) << 24);
}

std::string toUpperASCII(const std::string &s) {
  std::string out = s;
  for (char &c : out)
    c = static_cast<char>(std::toupper(static_cast<unsigned char>(c)));
  return out;
}

std::string menuVobFileName(int vts) {
  char name[32];
  if (vts == 0)
    return "VIDEO_TS.VOB";
  snprintf(name, sizeof(name), "VTS_%02d_0.VOB", vts);
  return name;
}

class Volume {
public:
  virtual ~Volume() = default;
  virtual bool readFile(const std::string &upperName, std::vector<uint8_t> &out) = 0;
  virtual bool readMenuSector(int vts, uint32_t sector, uint8_t *outSector) = 0;
  virtual uint32_t menuSectorCount(int vts) = 0;
};

class FolderVolume final : public Volume {
public:
  static std::unique_ptr<FolderVolume> open(NSURL *url) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *videoTS = nullptr;
    if ([[url.lastPathComponent uppercaseString] isEqualToString:@"VIDEO_TS"]) {
      videoTS = url;
    } else {
      NSArray<NSURL *> *items = [fm contentsOfDirectoryAtURL:url
                                  includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                                                     options:0
                                                       error:nil];
      for (NSURL *item in items) {
        if ([[item.lastPathComponent uppercaseString] isEqualToString:@"VIDEO_TS"]) {
          NSNumber *isDir = nil;
          if ([item getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil] && isDir.boolValue)
            videoTS = item;
        }
      }
    }
    if (!videoTS)
      return nullptr;
    NSArray<NSURL *> *items = [fm contentsOfDirectoryAtURL:videoTS
                                includingPropertiesForKeys:@[NSURLIsRegularFileKey]
                                                   options:NSDirectoryEnumerationSkipsHiddenFiles
                                                     error:nil];
    std::unordered_map<std::string, NSURL *> files;
    for (NSURL *item in items) {
      NSNumber *isReg = nil;
      if ([item getResourceValue:&isReg forKey:NSURLIsRegularFileKey error:nil] && isReg.boolValue)
        files[toUpperASCII(item.lastPathComponent.UTF8String)] = item;
    }
    if (!files.count("VIDEO_TS.IFO"))
      return nullptr;
    return std::unique_ptr<FolderVolume>(new FolderVolume(std::move(files)));
  }

  ~FolderVolume() override {
    for (auto &kv : menuFiles_)
      if (kv.second.fd >= 0)
        ::close(kv.second.fd);
  }

  bool readFile(const std::string &upperName, std::vector<uint8_t> &out) override {
    auto it = files_.find(upperName);
    if (it == files_.end())
      return false;
    NSNumber *size = nil;
    if (![it->second getResourceValue:&size forKey:NSURLFileSizeKey error:nil] ||
        size.unsignedLongLongValue > 64ULL * 1024 * 1024)
      return false;
    NSData *data = [NSData dataWithContentsOfURL:it->second options:NSDataReadingMappedIfSafe error:nil];
    if (!data)
      return false;
    const uint8_t *bytes = static_cast<const uint8_t *>(data.bytes);
    out.assign(bytes, bytes + data.length);
    return true;
  }

  bool readMenuSector(int vts, uint32_t sector, uint8_t *outSector) override {
    const Segment &seg = ensureMenuSegment(vts);
    if (seg.fd < 0 || sector >= seg.sectorCount)
      return false;
    return ::pread(seg.fd, outSector, kSectorSize, off_t(sector) * kSectorSize) ==
           ssize_t(kSectorSize);
  }

  uint32_t menuSectorCount(int vts) override { return ensureMenuSegment(vts).sectorCount; }

private:
  struct Segment {
    int fd = -1;
    uint32_t sectorCount = 0;
  };
  explicit FolderVolume(std::unordered_map<std::string, NSURL *> files) : files_(std::move(files)) {}

  const Segment &ensureMenuSegment(int vts) {
    auto it = menuFiles_.find(vts);
    if (it != menuFiles_.end())
      return it->second;
    Segment seg;
    auto fileIt = files_.find(menuVobFileName(vts));
    if (fileIt != files_.end()) {
      int fd = ::open(fileIt->second.fileSystemRepresentation, O_RDONLY);
      if (fd >= 0) {
        struct stat st {};
        if (fstat(fd, &st) == 0 && st.st_size >= ssize_t(kSectorSize)) {
          seg.fd = fd;
          seg.sectorCount = static_cast<uint32_t>(st.st_size / kSectorSize);
        } else {
          ::close(fd);
        }
      }
    }
    return menuFiles_.emplace(vts, seg).first->second;
  }

  std::unordered_map<std::string, NSURL *> files_;
  std::unordered_map<int, Segment> menuFiles_;
};

class UdfVolume final : public Volume {
public:
  static std::unique_ptr<UdfVolume> open(NSURL *url) {
    struct udfread *udf = udfread_init();
    if (!udf)
      return nullptr;
    if (udfread_open(udf, url.fileSystemRepresentation) != 0) {
      udfread_close(udf);
      return nullptr;
    }
    std::string videoTSDir;
    struct udfread_dir *root = udfread_opendir(udf, "/");
    if (root) {
      struct udfread_dirent entry {};
      while (udfread_readdir(root, &entry)) {
        if (entry.d_name && toUpperASCII(entry.d_name) == "VIDEO_TS") {
          videoTSDir = std::string("/") + entry.d_name;
          break;
        }
      }
      udfread_closedir(root);
    }
    std::unordered_map<std::string, std::string> files;
    struct udfread_dir *dir = videoTSDir.empty() ? nullptr : udfread_opendir(udf, videoTSDir.c_str());
    if (dir) {
      struct udfread_dirent entry {};
      while (udfread_readdir(dir, &entry)) {
        if (entry.d_name)
          files[toUpperASCII(entry.d_name)] = videoTSDir + "/" + entry.d_name;
      }
      udfread_closedir(dir);
    }
    if (!files.count("VIDEO_TS.IFO")) {
      udfread_close(udf);
      return nullptr;
    }
    return std::unique_ptr<UdfVolume>(new UdfVolume(udf, std::move(files)));
  }

  ~UdfVolume() override {
    for (auto &kv : menuFiles_)
      if (kv.second.file)
        udfread_file_close(kv.second.file);
    if (udf_)
      udfread_close(udf_);
  }

  bool readFile(const std::string &upperName, std::vector<uint8_t> &out) override {
    auto it = files_.find(upperName);
    if (it == files_.end())
      return false;
    struct udfread_file *f = udfread_file_open(udf_, it->second.c_str());
    if (!f)
      return false;
    int64_t size = udfread_file_size(f);
    if (size <= 0 || size > 64LL * 1024 * 1024) {
      udfread_file_close(f);
      return false;
    }
    out.assign(size_t(size), 0);
    size_t got = 0;
    while (got < out.size()) {
      ssize_t n = udfread_file_read(f, out.data() + got, out.size() - got);
      if (n <= 0) {
        udfread_file_close(f);
        return false;
      }
      got += size_t(n);
    }
    udfread_file_close(f);
    return true;
  }

  bool readMenuSector(int vts, uint32_t sector, uint8_t *outSector) override {
    Segment &seg = ensureMenuSegment(vts);
    if (!seg.file || sector >= seg.sectorCount)
      return false;
    int64_t offset = int64_t(sector) * kSectorSize;
    if (udfread_file_seek(seg.file, offset, SEEK_SET) != offset)
      return false;
    size_t got = 0;
    while (got < kSectorSize) {
      ssize_t n = udfread_file_read(seg.file, outSector + got, kSectorSize - got);
      if (n <= 0)
        return false;
      got += size_t(n);
    }
    return true;
  }

  uint32_t menuSectorCount(int vts) override { return ensureMenuSegment(vts).sectorCount; }

private:
  struct Segment {
    struct udfread_file *file = nullptr;
    uint32_t sectorCount = 0;
  };
  UdfVolume(struct udfread *udf, std::unordered_map<std::string, std::string> files)
      : udf_(udf), files_(std::move(files)) {}

  Segment &ensureMenuSegment(int vts) {
    auto it = menuFiles_.find(vts);
    if (it != menuFiles_.end())
      return it->second;
    Segment seg;
    auto fileIt = files_.find(menuVobFileName(vts));
    if (fileIt != files_.end()) {
      struct udfread_file *f = udfread_file_open(udf_, fileIt->second.c_str());
      if (f) {
        int64_t sz = udfread_file_size(f);
        if (sz >= ssize_t(kSectorSize)) {
          seg.file = f;
          seg.sectorCount = uint32_t(sz / kSectorSize);
        } else {
          udfread_file_close(f);
        }
      }
    }
    return menuFiles_.emplace(vts, seg).first->second;
  }

  struct udfread *udf_ = nullptr;
  std::unordered_map<std::string, std::string> files_;
  std::unordered_map<int, Segment> menuFiles_;
};

class IsoVolume final : public Volume {
public:
  static std::unique_ptr<IsoVolume> open(NSURL *url) {
    int fd = ::open(url.fileSystemRepresentation, O_RDONLY);
    if (fd < 0)
      return nullptr;
    uint8_t pvd[kSectorSize];
    bool found = false;
    for (int sector = 16; sector < 32; ++sector) {
      if (::pread(fd, pvd, kSectorSize, off_t(sector) * kSectorSize) != ssize_t(kSectorSize))
        break;
      if (pvd[0] == 1 && memcmp(pvd + 1, "CD001", 5) == 0) {
        found = true;
        break;
      }
      if (pvd[0] == 255)
        break;
    }
    if (!found) {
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
    const Entry *videoTS = nullptr;
    for (auto &e : rootEntries)
      if (e.isDir && e.name == "VIDEO_TS")
        videoTS = &e;
    std::vector<Entry> entries;
    if (!videoTS || !readDir(fd, videoTS->extent, videoTS->size, entries)) {
      ::close(fd);
      return nullptr;
    }
    std::unordered_map<std::string, Entry> files;
    for (auto &e : entries)
      if (!e.isDir)
        files[e.name] = e;
    if (!files.count("VIDEO_TS.IFO")) {
      ::close(fd);
      return nullptr;
    }
    return std::unique_ptr<IsoVolume>(new IsoVolume(fd, std::move(files)));
  }

  ~IsoVolume() override {
    if (fd_ >= 0)
      ::close(fd_);
  }

  bool readFile(const std::string &upperName, std::vector<uint8_t> &out) override {
    auto it = files_.find(upperName);
    if (it == files_.end() || it->second.size == 0 || it->second.size > 64U * 1024 * 1024)
      return false;
    out.assign(it->second.size, 0);
    return ::pread(fd_, out.data(), out.size(), off_t(it->second.extent) * kSectorSize) ==
           ssize_t(out.size());
  }

  bool readMenuSector(int vts, uint32_t sector, uint8_t *outSector) override {
    auto it = files_.find(menuVobFileName(vts));
    if (it == files_.end() || sector >= it->second.size / kSectorSize)
      return false;
    uint64_t absSector = uint64_t(it->second.extent) + sector;
    return ::pread(fd_, outSector, kSectorSize, off_t(absSector * kSectorSize)) ==
           ssize_t(kSectorSize);
  }

  uint32_t menuSectorCount(int vts) override {
    auto it = files_.find(menuVobFileName(vts));
    return it == files_.end() ? 0 : it->second.size / kSectorSize;
  }

private:
  struct Entry {
    std::string name;
    uint32_t extent = 0;
    uint32_t size = 0;
    bool isDir = false;
  };
  IsoVolume(int fd, std::unordered_map<std::string, Entry> files)
      : fd_(fd), files_(std::move(files)) {}

  static bool readDir(int fd, uint32_t extent, uint32_t length, std::vector<Entry> &out) {
    if (length == 0 || length > 4U * 1024 * 1024)
      return false;
    std::vector<uint8_t> buf(length);
    if (::pread(fd, buf.data(), length, off_t(extent) * kSectorSize) != ssize_t(length))
      return false;
    size_t pos = 0;
    while (pos < length) {
      uint8_t recLen = buf[pos];
      if (recLen == 0) {
        pos = ((pos / kSectorSize) + 1) * kSectorSize;
        continue;
      }
      if (pos + recLen > length || recLen < 34)
        break;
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
          e.isDir = (buf[pos + 25] & 0x02) != 0;
          out.push_back(std::move(e));
        }
      }
      pos += recLen;
    }
    return true;
  }

  int fd_ = -1;
  std::unordered_map<std::string, Entry> files_;
};

VideoFormat parseVideoFormat(const std::vector<uint8_t> &ifo, size_t offset) {
  VideoFormat fmt;
  if (ifo.size() < offset + 2)
    return fmt;
  uint16_t attr = read16BE(ifo.data() + offset);
  int videoStd = (attr >> 12) & 0x03;
  fmt.aspectCode = (attr >> 10) & 0x03;
  int picSize = (attr >> 2) & 0x03;
  static const int widths[4] = {720, 704, 352, 352};
  static const int ntscHeights[4] = {480, 480, 480, 240};
  static const int palHeights[4] = {576, 576, 576, 288};
  fmt.width = widths[picSize];
  fmt.height = videoStd == 1 ? palHeights[picSize] : ntscHeights[picSize];
  return fmt;
}

}

struct Disc::Impl {
  std::unique_ptr<Volume> volume;
  std::unordered_map<int, std::vector<uint8_t>> ifoCache;
};

Disc::Disc() = default;
Disc::~Disc() = default;

std::unique_ptr<Disc> Disc::open(NSURL *url) {
  std::unique_ptr<Volume> volume;
  NSNumber *isDir = nil;
  [url getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil];
  if (isDir.boolValue) {
    volume = FolderVolume::open(url);
  } else {
    volume = UdfVolume::open(url);
    if (!volume)
      volume = IsoVolume::open(url);
  }
  if (!volume)
    return nullptr;
  auto disc = std::unique_ptr<Disc>(new Disc());
  disc->impl_ = std::make_unique<Impl>();
  disc->impl_->volume = std::move(volume);
  return disc;
}

const std::vector<uint8_t> &Disc::ifo(int vts) {
  auto it = impl_->ifoCache.find(vts);
  if (it != impl_->ifoCache.end())
    return it->second;
  char name[32];
  if (vts == 0)
    snprintf(name, sizeof(name), "VIDEO_TS.IFO");
  else
    snprintf(name, sizeof(name), "VTS_%02d_0.IFO", vts);
  std::vector<uint8_t> bytes;
  // Not cached, so that a read that failed once can succeed later.
  if (!impl_->volume->readFile(name, bytes)) {
    static const std::vector<uint8_t> empty;
    return empty;
  }
  return impl_->ifoCache.emplace(vts, std::move(bytes)).first->second;
}

bool Disc::readMenuSector(int vts, uint32_t sector, uint8_t *outSector) {
  return impl_->volume->readMenuSector(vts, sector, outSector);
}

uint32_t Disc::menuSectorCount(int vts) { return impl_->volume->menuSectorCount(vts); }

std::optional<Pgc> Disc::firstPlayPgc() { return parseFirstPlayPgc(ifo(0)); }
std::optional<Pgc> Disc::vmgMenuPgc(int menuType) { return findVmgMenuPgc(ifo(0), menuType); }
std::optional<Pgc> Disc::vtsMenuPgc(int vts, int menuType) { return findVtsMenuPgc(ifo(vts), menuType); }
std::optional<Pgc> Disc::vtsTitleEntryPgc(int vts, int vtsTtn) {
  return findVtsTitleEntryPgc(ifo(vts), vtsTtn);
}
std::optional<Pgc> Disc::vtsPgc(int vts, int pgcn) { return vtsPgcByNumber(ifo(vts), pgcn); }
std::optional<Pgc> Disc::vmgPgc(int pgcn) { return vmgPgcByNumber(ifo(0), pgcn); }
std::optional<Pgc> Disc::vtsMenuPgcByNumber(int vts, int pgcn) {
  return ::vidcore::dvdmenu::vtsMenuPgcByNumber(ifo(vts), pgcn);
}
bool Disc::vtsPtt(int vts, int vtsTtn, int pttn, int &pgcn, int &pgn) {
  return vtsPttForTitle(ifo(vts), vtsTtn, pttn, pgcn, pgn);
}
bool Disc::globalTitleLocation(int globalTtn, int &vts, int &vtsTtn) {
  return ::vidcore::dvdmenu::globalTitleLocation(ifo(0), globalTtn, vts, vtsTtn);
}
bool Disc::menuCellAddress(bool vmgDomain, int vts, uint16_t vobId, uint8_t cellId,
                           uint32_t &firstSector, uint32_t &lastSector) {
  return ::vidcore::dvdmenu::menuCellAddress(ifo(vmgDomain ? 0 : vts), vmgDomain, vobId, cellId,
                                             firstSector, lastSector);
}

VideoFormat Disc::menuVideoFormat(int vts) { return parseVideoFormat(ifo(vts), 0x100); }
VideoFormat Disc::titleVideoFormat(int vts) { return parseVideoFormat(ifo(vts), 0x200); }

int Disc::menuAudioCoding(int vts) {
  const auto &bytes = ifo(vts);
  if (bytes.size() < 0x10C || read16BE(bytes.data() + 0x102) < 1)
    return -1;
  return (bytes[0x104] >> 5) & 0x07;
}

int Disc::titleAudioCoding(int vts, int physical) {
  const auto &bytes = ifo(vts);
  if (bytes.size() < 0x204 || physical < 0 ||
      physical >= read16BE(bytes.data() + 0x202))
    return -1;
  size_t off = 0x204 + size_t(physical) * 8;
  if (bytes.size() < off + 1)
    return -1;
  return (bytes[off] >> 5) & 0x07;
}

}
