// DVD menu navigation: a shadow VM on DVDMenuEngine (clean-room; see
// docs/clean-room-dvd-navigation.md). SPU packet assembly, decoding and
// highlight-overlay rendering below are this project's own code.

#import "DVDNavigation.h"
#import "DVDMenuEngine.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <memory>
#include <unordered_map>
#include <vector>

namespace {

using namespace vidcore::dvdmenu;

constexpr int kSectorSize = 2048;

uint32_t ycrcbToBGRA(uint32_t entry, uint8_t alpha4) {
  if (alpha4 == 0)
    return 0;
  double y = static_cast<double>((entry >> 16) & 0xFF) - 16.0;
  double cr = static_cast<double>((entry >> 8) & 0xFF) - 128.0;
  double cb = static_cast<double>(entry & 0xFF) - 128.0;
  auto clamp8 = [](double v) -> uint8_t {
    int iv = static_cast<int>(std::llround(v));
    return static_cast<uint8_t>(std::max(0, std::min(255, iv)));
  };
  uint8_t r = clamp8(1.164383 * y + 1.596027 * cr);
  uint8_t g = clamp8(1.164383 * y - 0.391762 * cb - 0.812968 * cr);
  uint8_t b = clamp8(1.164383 * y + 2.017232 * cb);
  uint8_t a = static_cast<uint8_t>((alpha4 * 255 + 7) / 15);
  // Premultiplied BGRA (kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little)
  uint8_t pr = static_cast<uint8_t>((r * a + 127) / 255);
  uint8_t pg = static_cast<uint8_t>((g * a + 127) / 255);
  uint8_t pb = static_cast<uint8_t>((b * a + 127) / 255);
  return (uint32_t(a) << 24) | (uint32_t(pr) << 16) | (uint32_t(pg) << 8) | pb;
}

void decodeSPUField(const uint8_t *spu, size_t spuSize, uint16_t startOff, uint16_t endOff,
                    int x1, int x2, int yStart, int yMax, int videoWidth,
                    std::vector<uint8_t> &indices) {
  if (startOff >= spuSize)
    return;
  size_t limit = std::min<size_t>(spuSize, endOff > startOff ? endOff : spuSize);
  size_t bytePos = startOff;
  int nibblePos = 0;

  auto nextNibble = [&]() -> int {
    if (bytePos >= limit)
      return -1;
    uint8_t b = spu[bytePos];
    if (nibblePos == 0) {
      nibblePos = 1;
      return (b >> 4) & 0x0F;
    } else {
      nibblePos = 0;
      ++bytePos;
      return b & 0x0F;
    }
  };
  auto alignByte = [&]() {
    if (nibblePos != 0) {
      nibblePos = 0;
      ++bytePos;
    }
  };

  for (int y = yStart; y <= yMax && bytePos < limit; y += 2) {
    int x = x1;
    while (x <= x2 && bytePos < limit) {
      int v = nextNibble();
      if (v < 0) break;
      if (v < 4) {
        int n2 = nextNibble();
        if (n2 < 0) break;
        v = (v << 4) | n2;
        if (v < 16) {
          int n3 = nextNibble();
          if (n3 < 0) break;
          v = (v << 4) | n3;
          if (v < 64) {
            int n4 = nextNibble();
            if (n4 < 0) break;
            v = (v << 4) | n4;
          }
        }
      }
      int count = v >> 2;
      uint8_t color = static_cast<uint8_t>(v & 3);
      if (count == 0)
        count = (x2 - x) + 1;
      int drawEnd = std::min(x2 + 1, x + count);
      if (y >= 0 && drawEnd > x) {
        uint8_t *row = indices.data() + y * videoWidth;
        for (int px = std::max(0, x); px < drawEnd && px < videoWidth; ++px)
          row[px] = color;
      }
      x += count;
    }
    alignByte();
  }
}

} // namespace

@interface DVDNavigation ()
@property(nonatomic, readwrite, nullable) NSString *titleID;
@property(nonatomic, readwrite) NSInteger titleRevision;
@property(nonatomic, readwrite) NSInteger seekRevision;
@property(nonatomic, readwrite) double seekTime;
@property(nonatomic, readwrite) int audioPID;
@property(nonatomic, readwrite) int subtitlePID;
@property(nonatomic, readwrite) NSInteger overlayRevision;
@property(nonatomic, readwrite, nullable) CGImageRef overlay;
@property(nonatomic, readwrite, nullable) NSString *failure;
@end

@implementation DVDNavigation {
  std::unique_ptr<Engine> _engine;

  uint32_t _clut[16];
  int _currentVTS;
  int _selectedButton; // Actual button number (SPRM 8 >> 10).
  int _activeSPUStream;
  unsigned _videoWidth;
  unsigned _videoHeight;
  NSTimeInterval _stillDeadline;
  BOOL _forceActionPending;
  BOOL _inInfiniteStill;
  BOOL _vmPaused;
  BOOL _initialized;
  BOOL _hasMenuNav;
  BOOL _finishingTitle;
  int32_t _finishingTitleNum;

  // Raw SPU packet assembly & decoded 2-bit indices
  std::vector<uint8_t> _spuBuffer;
  int _spuExpectedSize;
  std::vector<uint8_t> _spuIndices;
  uint8_t _spuNormColor[4];
  uint8_t _spuNormAlpha[4];
  BOOL _hasSPU;
  BOOL _overlayDirty;
}

- (nullable instancetype)initWithURL:(NSURL *)url error:(NSError **)error {
  self = [super init];
  if (!self) return nil;

  _audioPID = -1;
  _subtitlePID = -1;
  _selectedButton = 1;
  _activeSPUStream = -1;
  _videoWidth = 720;
  _videoHeight = 480;

  for (int i = 0; i < 16; ++i) {
    uint32_t y = static_cast<uint32_t>(16 + i * 14);
    _clut[i] = (y << 16) | (128u << 8) | 128u;
  }

  auto disc = Disc::open(url);
  if (!disc) {
    if (error) {
      *error = [NSError errorWithDomain:@"DVDNavigation" code:1
                                userInfo:@{NSLocalizedDescriptionKey : @"Could not open DVD navigation."}];
    }
    return nil;
  }
  _engine.reset(new Engine(std::move(disc)));
  _engine->start();

  BOOL enteredMenu = NO;
  for (int i = 0; i < 256; ++i) {
    if (![self stepVM])
      break;
    if (_engine->isMenuDomain()) {
      enteredMenu = YES;
      if (self.titleID && _hasSPU)
        break;
    } else if (_engine->isTitleDomain()) {
      // Skipping First Play titles is internal, ignoring user-operation prohibitions
      // that usually cover warning screens.
      if (_engine->menuCallTitle(false) || _engine->menuCallRoot(false)) {
        continue;
      }
      break;
    }
  }

  if (!enteredMenu && !_engine->isMenuDomain()) {
    [self cleanup];
    if (error) {
      *error = [NSError errorWithDomain:@"DVDNavigation" code:2
                                userInfo:@{NSLocalizedDescriptionKey : @"This disc does not contain a supported DVD menu."}];
    }
    return nil;
  }

  _initialized = YES;
  [self advanceToTime:0];
  return self;
}

- (void)cleanup {
  _engine.reset();
  if (_overlay) {
    CGImageRelease(_overlay);
    _overlay = nullptr;
  }
}

- (void)dealloc {
  [self cleanup];
}

- (void)syncEngineStreams {
  if (!_engine)
    return;
  _audioPID = _engine->audioPid();
  _subtitlePID = _engine->subtitlePid();
  _activeSPUStream = _engine->activeSubpictureStream();
  _currentVTS = _engine->domain() == Domain::Vmgm ? 0 : _engine->currentVts();
  int hl = _engine->highlightNumber();
  if (hl > 0)
    _selectedButton = hl;
}

- (BOOL)lookupMenuCellFirst:(uint32_t *)outFirst last:(uint32_t *)outLast {
  const DsiPacket *dsi = _engine ? _engine->currentDsi() : nullptr;
  if (!dsi)
    return NO;
  bool vmgDomain = _engine->domain() == Domain::Vmgm;
  uint32_t firstSec = 0, lastSec = 0;
  if (_engine->disc().menuCellAddress(vmgDomain, _engine->currentVts(), dsi->vobId, dsi->cellId,
                                      firstSec, lastSec)) {
    if (outFirst) *outFirst = firstSec;
    if (outLast) *outLast = lastSec;
    return YES;
  }
  if (dsi->nvPckLbn > 0) {
    if (outFirst) *outFirst = dsi->nvPckLbn;
    if (outLast) *outLast = dsi->nvPckLbn + dsi->vobuEa;
    return YES;
  }
  return NO;
}

- (void)feedMenuBlock:(const uint8_t *)block {
  if (block[0] != 0x00 || block[1] != 0x00 || block[2] != 0x01 || block[3] != 0xBA)
    return;
  uint8_t targetSubID = static_cast<uint8_t>(0x20 + (_activeSPUStream >= 0 ? _activeSPUStream : 0));
  size_t pos = 14 + (block[13] & 0x07);
  while (pos + 6 < kSectorSize) {
    if (block[pos] != 0x00 || block[pos + 1] != 0x00 || block[pos + 2] != 0x01)
      break;
    uint8_t sid = block[pos + 3];
    uint16_t pesLen = read16BE(block + pos + 4);
    size_t pesEnd = std::min<size_t>(kSectorSize, pos + 6 + pesLen);
    if (sid == 0xBB) {
      pos = pesEnd;
      continue;
    }
    if (sid == 0xBD && pos + 9 < pesEnd) {
      uint8_t headerDataLen = block[pos + 8];
      size_t payloadStart = pos + 9 + headerDataLen;
      if (payloadStart < pesEnd) {
        uint8_t subID = block[payloadStart];
        if (subID == targetSubID) {
          const uint8_t *spuData = block + payloadStart + 1;
          size_t spuLen = pesEnd - (payloadStart + 1);
          _spuBuffer.insert(_spuBuffer.end(), spuData, spuData + spuLen);
          if (_spuExpectedSize == 0 && _spuBuffer.size() >= 2) {
            _spuExpectedSize = read16BE(_spuBuffer.data());
            if (_spuExpectedSize < 4) {
              _spuBuffer.clear();
              _spuExpectedSize = 0;
            }
          }
          if (_spuBuffer.size() > 65536) {
            _spuBuffer.clear();
            _spuExpectedSize = 0;
          }
          if (_spuExpectedSize > 0 &&
              static_cast<int>(_spuBuffer.size()) >= _spuExpectedSize) {
            [self decodeRawSPU];
            _spuBuffer.clear();
            _spuExpectedSize = 0;
          }
        }
      }
    }
    pos = pesEnd;
  }
}

- (void)decodeRawSPU {
  size_t size = _spuBuffer.size();
  if (size < 4)
    return;
  const uint8_t *spu = _spuBuffer.data();
  uint16_t cmdOff = read16BE(spu + 2);
  if (cmdOff >= size)
    return;

  memset(_spuNormColor, 0, sizeof(_spuNormColor));
  memset(_spuNormAlpha, 0, sizeof(_spuNormAlpha));
  int x1 = 0, x2 = static_cast<int>(_videoWidth) - 1;
  int y1 = 0, y2 = static_cast<int>(_videoHeight) - 1;
  uint16_t topOff = 0, botOff = 0;

  size_t pos = cmdOff;
  for (int seq = 0; seq < 16 && pos + 4 <= size; ++seq) {
    uint16_t nextSeq = read16BE(spu + pos + 2);
    pos += 4;
    while (pos < size) {
      uint8_t cmd = spu[pos++];
      if (cmd == 0xFF)
        break;
      switch (cmd) {
        case 0x00:
        case 0x01:
        case 0x02:
          break;
        case 0x03: // SET_COLOR: e2, e1, p, b
          if (pos + 2 > size) { pos = size; break; }
          _spuNormColor[3] = (spu[pos] >> 4) & 0x0F;
          _spuNormColor[2] = spu[pos] & 0x0F;
          _spuNormColor[1] = (spu[pos + 1] >> 4) & 0x0F;
          _spuNormColor[0] = spu[pos + 1] & 0x0F;
          pos += 2;
          break;
        case 0x04: // SET_CONTR: e2, e1, p, b
          if (pos + 2 > size) { pos = size; break; }
          _spuNormAlpha[3] = (spu[pos] >> 4) & 0x0F;
          _spuNormAlpha[2] = spu[pos] & 0x0F;
          _spuNormAlpha[1] = (spu[pos + 1] >> 4) & 0x0F;
          _spuNormAlpha[0] = spu[pos + 1] & 0x0F;
          pos += 2;
          break;
        case 0x05: // SET_DAREA
          if (pos + 6 > size) { pos = size; break; }
          x1 = (int(spu[pos]) << 4) | (spu[pos + 1] >> 4);
          x2 = (int(spu[pos + 1] & 0x0F) << 8) | spu[pos + 2];
          y1 = (int(spu[pos + 3]) << 4) | (spu[pos + 4] >> 4);
          y2 = (int(spu[pos + 4] & 0x0F) << 8) | spu[pos + 5];
          pos += 6;
          break;
        case 0x06: // SET_DSPXA
          if (pos + 4 > size) { pos = size; break; }
          topOff = read16BE(spu + pos);
          botOff = read16BE(spu + pos + 2);
          pos += 4;
          break;
        case 0x07: // CHG_COLCON
          if (pos + 2 > size) { pos = size; break; }
          pos += read16BE(spu + pos);
          break;
        default:
          pos = size;
          break;
      }
    }
    if (nextSeq <= cmdOff || nextSeq >= size || nextSeq < pos)
      break;
    pos = nextSeq;
  }

  if (x2 < x1 || y2 < y1 || topOff == 0)
    return;

  _spuIndices.assign(_videoWidth * _videoHeight, 0);
  int yMax = std::min(y2, static_cast<int>(_videoHeight) - 1);
  decodeSPUField(spu, size, topOff, botOff, x1, x2, y1, yMax, static_cast<int>(_videoWidth), _spuIndices);
  if (botOff > 0)
    decodeSPUField(spu, size, botOff, cmdOff, x1, x2, y1 + 1, yMax, static_cast<int>(_videoWidth), _spuIndices);

  _hasSPU = YES;
  _overlayDirty = YES;
}

- (void)rebuildOverlay {
  _overlayDirty = NO;
  const HighlightInfo *hli = _engine ? _engine->currentHighlight() : nullptr;
  if (!_engine || !_engine->isMenuDomain() || !hli || hli->buttons.empty()) {
    if (_overlay) {
      CGImageRelease(_overlay);
      _overlay = nullptr;
      self.overlayRevision += 1;
    }
    return;
  }

  int btnIdx = _engine->highlightIndex();
  if (btnIdx < 0)
    btnIdx = std::max(0, std::min<int>(_selectedButton - hli->startingButton,
                                       int(hli->buttons.size()) - 1));
  if (btnIdx >= int(hli->buttons.size()))
    btnIdx = int(hli->buttons.size()) - 1;
  const ButtonInfo &button = hli->buttons[size_t(btnIdx)];

  int bx0 = std::max(0, std::min<int>(button.xStart, _videoWidth));
  int bx1 = std::max(bx0, std::min<int>(button.xEnd + 1, _videoWidth));
  int by0 = std::max(0, std::min<int>(button.yStart, _videoHeight));
  int by1 = std::max(by0, std::min<int>(button.yEnd + 1, _videoHeight));
  uint32_t hlPalette = button.selectionPalette;

  std::vector<uint32_t> pixels(_videoWidth * _videoHeight, 0);

  if (_hasSPU && _spuIndices.size() == _videoWidth * _videoHeight) {
    uint32_t normRGBA[4] = {};
    uint32_t btnRGBA[4] = {};
    for (int i = 0; i < 4; ++i) {
      normRGBA[i] = ycrcbToBGRA(_clut[_spuNormColor[i] & 0x0F], _spuNormAlpha[i] & 0x0F);
      uint8_t ci = static_cast<uint8_t>((hlPalette >> (16 + i * 4)) & 0x0F);
      uint8_t alpha = static_cast<uint8_t>((hlPalette >> (i * 4)) & 0x0F);
      btnRGBA[i] = ycrcbToBGRA(_clut[ci], alpha);
    }

    for (unsigned y = 0; y < _videoHeight; ++y) {
      const uint8_t *srcRow = _spuIndices.data() + y * _videoWidth;
      uint32_t *dstRow = pixels.data() + y * _videoWidth;
      bool inY = static_cast<int>(y) >= by0 && static_cast<int>(y) < by1;
      for (unsigned x = 0; x < _videoWidth; ++x) {
        uint8_t idx = srcRow[x] & 0x03;
        if (inY && static_cast<int>(x) >= bx0 && static_cast<int>(x) < bx1)
          dstRow[x] = btnRGBA[idx];
        else
          dstRow[x] = normRGBA[idx];
      }
    }
  } else if (bx1 > bx0 && by1 > by0) {
    const uint32_t border = 0xCCFFD60Au;
    const int thickness = 3;
    for (int y = by0; y < by1; ++y) {
      for (int x = bx0; x < bx1; ++x) {
        if (x < bx0 + thickness || x >= bx1 - thickness ||
            y < by0 + thickness || y >= by1 - thickness) {
          pixels[y * _videoWidth + x] = border;
        }
      }
    }
  }

  CFDataRef data = CFDataCreate(kCFAllocatorDefault,
                                reinterpret_cast<const UInt8 *>(pixels.data()),
                                pixels.size() * sizeof(uint32_t));
  CGDataProviderRef provider = CGDataProviderCreateWithCFData(data);
  CFRelease(data);
  CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
  CGImageRef img = CGImageCreate(
      _videoWidth, _videoHeight, 8, 32, _videoWidth * sizeof(uint32_t), cs,
      static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst) | kCGBitmapByteOrder32Little,
      provider, nullptr, false, kCGRenderingIntentDefault);
  CGColorSpaceRelease(cs);
  CGDataProviderRelease(provider);

  if (_overlay)
    CGImageRelease(_overlay);
  _overlay = img;
  self.overlayRevision += 1;
}

- (void)beginTransition {
  _inInfiniteStill = NO;
  _stillDeadline = 0;
  _forceActionPending = NO;
  _vmPaused = NO;
  _hasMenuNav = NO;
  _hasSPU = NO;
  _spuBuffer.clear();
  _spuExpectedSize = 0;
  _spuIndices.clear();
}

- (BOOL)stepVM {
  if (!_engine)
    return NO;
  Event event = _engine->next();

  switch (event.kind) {
    case EventKind::Block:
      if (_engine->isMenuDomain()) {
        [self feedMenuBlock:event.block.data()];
      }
      break;
    case EventKind::NavPacket:
      if (_engine->isMenuDomain()) {
        _finishingTitle = NO;
        _hasMenuNav = YES;
        uint32_t firstSec = 0, lastSec = 0;
        if ([self lookupMenuCellFirst:&firstSec last:&lastSec]) {
          int vts = _engine->domain() == Domain::Vmgm ? 0 : _engine->currentVts();
          NSString *nextID = [NSString stringWithFormat:@"menu:%d:%u:%u", vts, firstSec, lastSec];
          if (![nextID isEqualToString:self.titleID]) {
            self.titleID = nextID;
            self.titleRevision += 1;
            _spuBuffer.clear();
            _spuExpectedSize = 0;
            _hasSPU = NO;
          }
        }
        _overlayDirty = YES;
      }
      break;
    case EventKind::PgcEntered: {
      _currentVTS = event.vts;
      if (event.videoFormat.width > 0 && event.videoFormat.height > 0) {
        if (_videoWidth != unsigned(event.videoFormat.width) ||
            _videoHeight != unsigned(event.videoFormat.height)) {
          _spuIndices.clear();
          _hasSPU = NO;
        }
        _videoWidth = unsigned(event.videoFormat.width);
        _videoHeight = unsigned(event.videoFormat.height);
      }
      memcpy(_clut, event.clut.data(), sizeof(_clut));
      _spuBuffer.clear();
      _spuExpectedSize = 0;
      _spuIndices.clear();
      _hasSPU = NO;
      _hasMenuNav = NO;
      _overlayDirty = YES;
      break;
    }
    case EventKind::CellEntered:
      if (_engine->isMenuDomain()) {
        _hasMenuNav = NO;
        _hasSPU = NO;
        _spuBuffer.clear();
        _spuExpectedSize = 0;
        _overlayDirty = YES;
      }
      break;
    case EventKind::TitleEntered: {
      int32_t titleNum = event.globalTitle;
      int32_t partNum = event.program;
      if (titleNum > 0) {
        if (_finishingTitle && titleNum == _finishingTitleNum) {
          break;
        }
        _finishingTitle = NO;
        NSString *nextID = [NSString stringWithFormat:@"Title %d", titleNum];
        // Re-entering the playing title (chapter search, JumpTT to itself)
        // always seeks, even to 0; a new title only when it starts later.
        BOOL sameTitle = [nextID isEqualToString:self.titleID];
        if (event.isResume || sameTitle || (partNum > 1 && event.elapsed90k > 0)) {
          self.seekTime = static_cast<double>(event.elapsed90k) / 90000.0;
          self.seekRevision += 1;
        }
        if (![nextID isEqualToString:self.titleID]) {
          self.titleID = nextID;
          self.titleRevision += 1;
        }
        _vmPaused = YES;
      }
      _overlayDirty = YES;
      break;
    }
    case EventKind::HighlightChanged:
      _selectedButton = std::max<int>(1, event.highlightNumber);
      _overlayDirty = YES;
      break;
    case EventKind::Still:
      if (event.infiniteStill) {
        _inInfiniteStill = YES;
        _stillDeadline = 0;
      } else {
        _inInfiniteStill = NO;
        _stillDeadline = NSProcessInfo.processInfo.systemUptime + event.stillSeconds;
      }
      _vmPaused = YES;
      _overlayDirty = YES;
      break;
    case EventKind::Stopped:
      _finishingTitle = NO;
      _vmPaused = YES;
      break;
    case EventKind::Failed:
      if (_initialized && !self.failure) {
        int32_t titleNum = _engine->currentGlobalTitle();
        if (titleNum > 0) {
          self.failure = [NSString stringWithFormat:@"Title %d is not playable on this disc.", titleNum];
        } else {
          self.failure = event.message.empty()
              ? @"DVD navigation failed."
              : [NSString stringWithUTF8String:event.message.c_str()];
        }
      }
      _vmPaused = YES;
      [self syncEngineStreams];
      return NO;
  }
  [self syncEngineStreams];
  return YES;
}

- (BOOL)menuReadyToPause {
  if (!_engine || !_engine->isMenuDomain() || !_hasMenuNav ||
      !self.titleID || !_hasSPU)
    return NO;
  const HighlightInfo *hli = _engine->currentHighlight();
  return hli && !hli->buttons.empty();
}

- (void)advanceToTime:(double)seconds {
  if (!_engine || _failure)
    return;
  _engine->setTitlePosition(seconds);
  if (_stillDeadline > 0 && NSProcessInfo.processInfo.systemUptime >= _stillDeadline) {
    _stillDeadline = 0;
    _vmPaused = NO;
    _inInfiniteStill = NO;
    if (_forceActionPending) {
      _forceActionPending = NO;
      if (_engine->activateForceAction() && _engine->lastActionTransferred()) {
        [self beginTransition];
        [self advanceToTime:0];
        return;
      }
    } else {
      _engine->skipStill();
    }
  }
  if (_engine->pollNavTimer())
    _vmPaused = NO;
  if (!_vmPaused && !_inInfiniteStill) {
    for (int i = 0; i < 256; ++i) {
      if (![self stepVM])
        break;
      if (_vmPaused || _inInfiniteStill)
        break;
      if ([self menuReadyToPause]) {
        _vmPaused = YES;
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        int still = _engine->currentCellStillSeconds();
        if (still > 0) {
          _stillDeadline = now + still;
          _inInfiniteStill = NO;
        }
        double forceDelay = _engine->forceActionDelaySeconds();
        if (forceDelay > 0 && _engine->forceActionNumber() > 0 &&
            !_engine->forceActionConsumed() && !_forceActionPending &&
            (_stillDeadline == 0 || now + forceDelay < _stillDeadline)) {
          _stillDeadline = now + forceDelay;
          _forceActionPending = YES;
          _inInfiniteStill = NO;
        }
        break;
      }
    }
  }
  if (_overlayDirty)
    [self rebuildOverlay];
}

- (void)notifyPlaybackFinished {
  if (!_engine || _failure || !_engine->isTitleDomain())
    return;
  _finishingTitleNum = _engine->currentGlobalTitle();
  _engine->notifyTitleFinished();
  _finishingTitle = YES;
  [self beginTransition];
  for (int i = 0; i < 2048; ++i) {
    if (![self stepVM])
      break;
    if (_vmPaused || _inInfiniteStill)
      break;
    if ([self menuReadyToPause]) {
      _vmPaused = YES;
      break;
    }
  }
  _finishingTitle = NO;
  if (_overlayDirty)
    [self rebuildOverlay];
}

- (void)finishAction:(BOOL)acted {
  if (!acted)
    return;
  if (_engine->lastActionTransferred()) {
    [self beginTransition];
    [self advanceToTime:0];
  } else {
    int hl = _engine->highlightNumber();
    if (hl > 0)
      _selectedButton = hl;
    [self rebuildOverlay];
  }
}

- (BOOL)popupMenuAvailable {
  return NO;
}

- (BOOL)inMenu {
  return _engine && _engine->isMenuDomain();
}

- (NSInteger)titleNumber {
  return _engine && _engine->isTitleDomain() ? _engine->currentGlobalTitle() : 0;
}

- (NSInteger)chapterNumber {
  return _engine && _engine->isTitleDomain() ? _engine->currentProgram() : 0;
}

- (BOOL)canPerformAction:(HDMVMenuAction)action {
  if (!_engine || _failure)
    return NO;
  switch (action) {
    case HDMVMenuActionTopMenu:
      return _engine->canMenuCall(2) || _engine->canMenuCall(3);
    case HDMVMenuActionPopup:
    case HDMVMenuActionRootMenu:
      return _engine->canMenuCall(3);
    case HDMVMenuActionSubtitleMenu:
      return _engine->canMenuCall(4);
    case HDMVMenuActionAudioMenu:
      return _engine->canMenuCall(5);
    case HDMVMenuActionAngleMenu:
      return _engine->canMenuCall(6);
    case HDMVMenuActionChapterMenu:
      return _engine->canMenuCall(7);
    case HDMVMenuActionReturn:
      return _engine->canGoUp();
    case HDMVMenuActionResume:
      return _engine->canResume();
    case HDMVMenuActionUp:
    case HDMVMenuActionDown:
    case HDMVMenuActionLeft:
    case HDMVMenuActionRight:
    case HDMVMenuActionActivate:
      return _engine->isMenuDomain() && _engine->currentHighlight() &&
             !_engine->isUserOpProhibited(UserOp::ButtonSelectOrActivate);
  }
  return NO;
}

- (BOOL)sendAction:(HDMVMenuAction)action {
  if (!_engine || _failure)
    return NO;
  bool acted = false;
  switch (action) {
    case HDMVMenuActionTopMenu:
      acted = _engine->menuCallTitle() || _engine->menuCallRoot();
      break;
    case HDMVMenuActionPopup:
    case HDMVMenuActionRootMenu:
      acted = _engine->menuCallRoot();
      break;
    case HDMVMenuActionSubtitleMenu:
      acted = _engine->menuCall(4);
      break;
    case HDMVMenuActionAudioMenu:
      acted = _engine->menuCall(5);
      break;
    case HDMVMenuActionAngleMenu:
      acted = _engine->menuCall(6);
      break;
    case HDMVMenuActionChapterMenu:
      acted = _engine->menuCall(7);
      break;
    case HDMVMenuActionReturn:
      acted = _engine->goUp();
      break;
    case HDMVMenuActionResume:
      acted = _engine->resumeFromMenu();
      break;
    case HDMVMenuActionUp:
      acted = _engine->selectDirection(Direction::Up);
      break;
    case HDMVMenuActionDown:
      acted = _engine->selectDirection(Direction::Down);
      break;
    case HDMVMenuActionLeft:
      acted = _engine->selectDirection(Direction::Left);
      break;
    case HDMVMenuActionRight:
      acted = _engine->selectDirection(Direction::Right);
      break;
    case HDMVMenuActionActivate:
      acted = _engine->activateHighlighted();
      break;
  }
  [self finishAction:acted];
  return acted;
}

- (BOOL)isOperationAllowed:(HDMVUserOperation)operation {
  if (!_engine || _failure)
    return NO;
  // Outside a title the player is showing a menu clip; leave it alone.
  if (!_engine->isTitleDomain())
    return operation != HDMVUserOperationTimeSearch;
  switch (operation) {
    case HDMVUserOperationTimeSearch:
    case HDMVUserOperationChapterSearch:
      return !_engine->isUserOpProhibited(UserOp::TimeOrChapterSearch);
    case HDMVUserOperationNextChapter:
      return !_engine->isUserOpProhibited(UserOp::NextChapterSearch);
    case HDMVUserOperationPreviousChapter:
      return !_engine->isUserOpProhibited(UserOp::PreviousChapterSearch);
    case HDMVUserOperationAudioChange:
      return !_engine->isUserOpProhibited(UserOp::AudioStreamChange);
    case HDMVUserOperationSubtitleChange:
      return !_engine->isUserOpProhibited(UserOp::SubpictureStreamChange);
    case HDMVUserOperationAngleChange:
      return !_engine->isUserOpProhibited(UserOp::AngleChange);
  }
  return NO;
}

- (BOOL)selectButtonNumber:(NSInteger)number {
  if (!_engine || _failure || number < 1 || number > 99)
    return NO;
  bool acted = _engine->selectButtonNumber(int(number));
  [self finishAction:acted];
  return acted;
}

- (BOOL)playChapter:(NSInteger)chapter operation:(HDMVUserOperation)operation {
  if (!_engine || _failure || chapter < 1 || chapter > 999)
    return NO;
  UserOp op = operation == HDMVUserOperationNextChapter ? UserOp::NextChapterSearch
            : operation == HDMVUserOperationPreviousChapter ? UserOp::PreviousChapterSearch
                                                             : UserOp::TimeOrChapterSearch;
  bool acted = _engine->playChapter(int(chapter), op);
  if (acted) {
    // Same-PGC chapters queue TitleEntered; other PGCs enter through the VM.
    _vmPaused = NO;
    for (int i = 0; i < 256; ++i) {
      if (![self stepVM] || _vmPaused || _inInfiniteStill)
        break;
    }
  }
  return acted;
}

- (BOOL)selectAudioPID:(int)pid {
  if (!_engine || _failure || !_engine->selectAudioPid(pid))
    return NO;
  [self syncEngineStreams];
  return YES;
}

- (BOOL)selectSubtitlePID:(int)pid {
  if (!_engine || _failure || !_engine->selectSubtitlePid(pid))
    return NO;
  [self syncEngineStreams];
  return YES;
}

- (BOOL)selectAngle:(NSInteger)angle {
  return _engine && !_failure && _engine->selectAngle(int(angle));
}

- (void)hoverAtX:(double)x y:(double)y {
  if (!_engine)
    return;
  int32_t px = static_cast<int32_t>(std::llround(std::max(0.0, std::min(1.0, x)) * _videoWidth));
  int32_t py = static_cast<int32_t>(std::llround(std::max(0.0, std::min(1.0, y)) * _videoHeight));
  if (_engine->mouseSelect(px, py)) {
    int hl = _engine->highlightNumber();
    if (hl > 0)
      _selectedButton = hl;
    [self rebuildOverlay];
  }
}

- (void)clickAtX:(double)x y:(double)y {
  if (!_engine)
    return;
  int32_t px = static_cast<int32_t>(std::llround(std::max(0.0, std::min(1.0, x)) * _videoWidth));
  int32_t py = static_cast<int32_t>(std::llround(std::max(0.0, std::min(1.0, y)) * _videoHeight));
  if (_engine->mouseActivate(px, py)) {
    if (_engine->lastActionTransferred()) {
      [self beginTransition];
      [self advanceToTime:0];
    } else {
      int hl = _engine->highlightNumber();
      if (hl > 0)
        _selectedButton = hl;
      [self rebuildOverlay];
    }
  }
}

@end
