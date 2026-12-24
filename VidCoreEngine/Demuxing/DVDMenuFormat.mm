// Clean-room implementation from published DVD-Video documentation (see docs/clean-room-dvd-navigation.md).
#import "DVDMenuFormat.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <random>

namespace vidcore::dvdmenu {

uint16_t read16BE(const uint8_t *p) {
  return (uint16_t(p[0]) << 8) | p[1];
}

uint32_t read32BE(const uint8_t *p) {
  return (uint32_t(read16BE(p)) << 16) | read16BE(p + 2);
}

uint64_t parseBcdTime90k(const uint8_t *bcd) {
  auto fromBCD = [](uint8_t v) -> uint64_t { return uint64_t((v >> 4) * 10 + (v & 0x0F)); };
  uint64_t hh = fromBCD(bcd[0]);
  uint64_t mm = fromBCD(bcd[1]);
  uint64_t ss = fromBCD(bcd[2]);
  uint64_t frames = fromBCD(bcd[3] & 0x3F);
  uint8_t rateCode = (bcd[3] >> 6) & 0x03;
  uint64_t ticksPerFrame = (rateCode == 1) ? 3600 : 3000;
  return ((hh * 3600 + mm * 60 + ss) * 90000ULL) + frames * ticksPerFrame;
}

namespace {

constexpr size_t kSectorSize = 2048;
// NAV pack sector layout (PCI packet at 0x26, DSI packet at 0x400).
constexpr size_t kPciPacketOffset = 0x26;
constexpr size_t kPciTableOffset = 0x2D; // PCI_GI
constexpr size_t kHliGiOffset = kPciTableOffset + 0x60;
constexpr size_t kSlColiOffset = kHliGiOffset + 0x16;
constexpr size_t kBtnItOffset = kSlColiOffset + 24;
constexpr size_t kDsiPacketOffset = 0x400;
constexpr size_t kDsiTableOffset = kDsiPacketOffset + 7;

bool rangeIn(const uint8_t *base, size_t length, size_t offset, size_t needed) {
  (void)base;
  return offset <= length && needed <= length - offset;
}

bool sectorHasPackHeader(const uint8_t *s, size_t len) {
  return len >= 4 && s[0] == 0x00 && s[1] == 0x00 && s[2] == 0x01 && s[3] == 0xBA;
}

int authoredButtonNumber(const HighlightInfo &hli, int raw) {
  // Adjacency/force fields are button numbers; tolerate 1-based VOBU-relative indexes.
  if (raw >= hli.startingButton && raw < hli.startingButton + hli.buttonCount)
    return raw;
  if (raw >= 1 && raw <= hli.buttonCount)
    return hli.startingButton + raw - 1;
  if (raw >= 1 && raw <= 36)
    return raw;
  return 0;
}

}

bool isNavPackSector(const uint8_t *sector, size_t length) {
  if (!sector || !sectorHasPackHeader(sector, length))
    return false;
  if (length < kDsiTableOffset)
    return false;
  if (sector[kPciPacketOffset] != 0x00 || sector[kPciPacketOffset + 1] != 0x00 ||
      sector[kPciPacketOffset + 2] != 0x01 || sector[kPciPacketOffset + 3] != 0xBF ||
      sector[kPciPacketOffset + 6] != 0x00)
    return false;
  if (sector[kDsiPacketOffset] != 0x00 || sector[kDsiPacketOffset + 1] != 0x00 ||
      sector[kDsiPacketOffset + 2] != 0x01 || sector[kDsiPacketOffset + 3] != 0xBF ||
      sector[kDsiPacketOffset + 6] != 0x01)
    return false;
  return true;
}

bool parsePciPacket(const uint8_t *sector, size_t length, PciPacket &out) {
  if (!isNavPackSector(sector, length))
    return false;
  const uint8_t *gi = sector + kPciTableOffset;
  PciPacket pci;
  pci.nvPckLbn = read32BE(gi + 0x00);
  pci.vobuCategory = read16BE(gi + 0x04);
  pci.uopControl = read32BE(gi + 0x08);
  pci.startPtm = read32BE(gi + 0x0C);
  pci.endPtm = read32BE(gi + 0x10);
  pci.sequenceEndPtm = read32BE(gi + 0x14);
  pci.cellElapsed90k = parseBcdTime90k(gi + 0x18);

  const uint8_t *hli = sector + kHliGiOffset;
  HighlightInfo &h = pci.hli;
  h.status = static_cast<uint8_t>(read16BE(hli + 0x00) & 0x03);
  h.startPtm = read32BE(hli + 0x02);
  h.endPtm = read32BE(hli + 0x06);
  h.selectionEndPtm = read32BE(hli + 0x0A);
  h.buttonMode = read16BE(hli + 0x0E);
  h.startingButton = hli[0x10] & 0x3F;
  if (h.startingButton == 0)
    h.startingButton = 1;
  h.buttonCount = hli[0x11] & 0x3F;
  h.numericallySelectable = hli[0x12] & 0x3F;
  h.forceSelect = hli[0x14] & 0x3F;
  h.forceAction = hli[0x15] & 0x3F;

  for (int s = 0; s < 3; ++s)
    for (int i = 0; i < 8; ++i)
      h.schemes[s][i] = sector[kSlColiOffset + s * 8 + i];

  if (h.buttonCount > 36 || !rangeIn(sector, length, kBtnItOffset, size_t(h.buttonCount) * 18))
    return false;
  h.buttons.reserve(h.buttonCount);
  for (int i = 0; i < h.buttonCount; ++i) {
    const uint8_t *b = sector + kBtnItOffset + i * 18;
    ButtonInfo btn;
    btn.index = i;
    btn.number = h.startingButton + i;
    btn.colorScheme = (b[0] >> 6) & 0x03;
    btn.xStart = static_cast<uint16_t>(((b[0] & 0x3F) << 4) | (b[1] >> 4));
    btn.xEnd = static_cast<uint16_t>(((b[1] & 0x03) << 8) | b[2]);
    // Byte 3: auto_action_mode (2 bits), then the top 6 bits of y_start.
    btn.autoAction = (b[3] >> 6) == 1; // 2 and 3 are reserved.
    btn.yStart = static_cast<uint16_t>(((b[3] & 0x3F) << 4) | (b[4] >> 4));
    btn.yEnd = static_cast<uint16_t>(((b[4] & 0x03) << 8) | b[5]);
    btn.up = b[6] & 0x3F;
    btn.down = b[7] & 0x3F;
    btn.left = b[8] & 0x3F;
    btn.right = b[9] & 0x3F;
    for (int k = 0; k < 8; ++k)
      btn.command.bytes[k] = b[10 + k];
    int scheme = btn.colorScheme;
    if (scheme >= 1 && scheme <= 3) {
      const uint8_t *sc = h.schemes[scheme - 1].data();
      btn.selectionPalette = read32BE(sc);
      btn.actionPalette = read32BE(sc + 4);
    }
    h.buttons.push_back(btn);
  }
  out = pci;
  return true;
}

bool parseDsiPacket(const uint8_t *sector, size_t length, DsiPacket &out) {
  if (!isNavPackSector(sector, length))
    return false;
  const uint8_t *gi = sector + kDsiTableOffset;
  DsiPacket dsi;
  dsi.nvPckScr = read32BE(gi + 0x00);
  dsi.nvPckLbn = read32BE(gi + 0x04);
  dsi.vobuEa = read32BE(gi + 0x08);
  dsi.vobId = read16BE(gi + 0x18);
  dsi.cellId = gi[0x1B];
  dsi.cellElapsed90k = parseBcdTime90k(gi + 0x1C);
  const uint8_t *sml = gi + 0x20;
  dsi.smlCategory = read16BE(sml + 0x00);
  dsi.ilvuEa = read32BE(sml + 0x02);
  dsi.nextIlvuSa = read32BE(sml + 0x06);
  dsi.vobVideoStartPtm = read32BE(sml + 0x0C);
  dsi.vobVideoEndPtm = read32BE(sml + 0x10);
  out = dsi;
  return true;
}

int highlightIndexForNumber(const HighlightInfo &hli, int number) {
  for (const auto &btn : hli.buttons)
    if (btn.number == number)
      return btn.index;
  return -1;
}

int buttonNumberAtPoint(const HighlightInfo &hli, int x, int y) {
  for (const auto &btn : hli.buttons) {
    if (x >= btn.xStart && x <= btn.xEnd && y >= btn.yStart && y <= btn.yEnd)
      return btn.number;
  }
  return 0;
}

int buttonNumberInDirection(const HighlightInfo &hli, int currentNumber, Direction dir) {
  if (hli.buttons.empty())
    return currentNumber;
  int curIdx = highlightIndexForNumber(hli, currentNumber);
  if (curIdx < 0)
    curIdx = 0;
  const ButtonInfo &cur = hli.buttons[size_t(curIdx)];
  int authored = dir == Direction::Up ? cur.up
                 : dir == Direction::Down ? cur.down
                 : dir == Direction::Left ? cur.left
                                          : cur.right;
  int resolved = authoredButtonNumber(hli, authored);
  if (resolved > 0 && resolved != cur.number &&
      highlightIndexForNumber(hli, resolved) >= 0)
    return resolved;

  // Geometric fallback: nearest button centre strictly in that direction.
  double cx = (double(cur.xStart) + cur.xEnd) / 2.0;
  double cy = (double(cur.yStart) + cur.yEnd) / 2.0;
  int best = cur.number;
  double bestScore = 1e100;
  for (const auto &btn : hli.buttons) {
    if (btn.number == cur.number)
      continue;
    double bx = (double(btn.xStart) + btn.xEnd) / 2.0;
    double by = (double(btn.yStart) + btn.yEnd) / 2.0;
    double dx = bx - cx, dy = by - cy;
    double primary = 0, secondary = 0;
    bool inDirection = false;
    switch (dir) {
      case Direction::Right: inDirection = dx > 0; primary = dx; secondary = std::abs(dy); break;
      case Direction::Left: inDirection = dx < 0; primary = -dx; secondary = std::abs(dy); break;
      case Direction::Down: inDirection = dy > 0; primary = dy; secondary = std::abs(dx); break;
      case Direction::Up: inDirection = dy < 0; primary = -dy; secondary = std::abs(dx); break;
    }
    if (!inDirection)
      continue;
    double score = primary * 4.0 + secondary;
    if (score < bestScore) {
      bestScore = score;
      best = btn.number;
    }
  }
  return best;
}

// MARK: - PGC parsing

namespace {

// Far above what discs use. The tables can point many entries at the same bytes, so the file's size is no limit.
constexpr int kMaxCommandsPerPgc = 1024;
constexpr int kMaxMenuPgcs = 8192;

std::optional<Pgc> parsePgcSpan(const uint8_t *ifo, size_t length, size_t offset) {
  if (!rangeIn(ifo, length, offset, 0xEC))
    return std::nullopt;
  const uint8_t *pgc = ifo + offset;
  Pgc out;
  int nrPrograms = pgc[2];
  int nrCells = pgc[3];
  out.duration90k = parseBcdTime90k(pgc + 4);
  out.prohibitedOps = read32BE(pgc + 0x08);
  out.nextPgc = read16BE(pgc + 0x9C);
  out.prevPgc = read16BE(pgc + 0x9E);
  out.goUpPgc = read16BE(pgc + 0xA0);
  out.stillTime = pgc[0xA3];
  for (int i = 0; i < 8; ++i)
    out.audioControl[i] = read16BE(pgc + 0x0C + i * 2);
  for (int i = 0; i < 32; ++i)
    for (int k = 0; k < 4; ++k)
      out.subpControl[i][k] = pgc[0x1C + i * 4 + k];
  for (int i = 0; i < 16; ++i)
    out.clut[i] = read32BE(pgc + 0xA4 + i * 4);

  uint16_t cmdOff = read16BE(pgc + 0xE4);
  uint16_t progOff = read16BE(pgc + 0xE6);
  uint16_t cellOff = read16BE(pgc + 0xE8);
  uint16_t cellPosOff = read16BE(pgc + 0xEA);

  if (cmdOff > 0 && rangeIn(ifo, length, offset + cmdOff, 8)) {
    const uint8_t *ct = pgc + cmdOff;
    int nrPre = read16BE(ct + 0);
    int nrPost = read16BE(ct + 2);
    int nrCellCmds = read16BE(ct + 4);
    if (nrPre + nrPost + nrCellCmds > kMaxCommandsPerPgc)
      return std::nullopt;
    auto readCommands = [&](int count, size_t at, std::vector<NavCommand> &dst) -> bool {
      if (!rangeIn(ifo, length, offset + cmdOff + at, size_t(count) * 8))
        return false;
      dst.reserve(count);
      for (int i = 0; i < count; ++i) {
        NavCommand cmd;
        for (int k = 0; k < 8; ++k)
          cmd.bytes[k] = ct[at + i * 8 + k];
        dst.push_back(cmd);
      }
      return true;
    };
    if (!readCommands(nrPre, 8, out.preCommands) ||
        !readCommands(nrPost, 8 + size_t(nrPre) * 8, out.postCommands) ||
        !readCommands(nrCellCmds, 8 + size_t(nrPre + nrPost) * 8, out.cellCommands))
      return std::nullopt;
  }

  if (nrPrograms > 0) {
    if (!rangeIn(ifo, length, offset + progOff, size_t(nrPrograms)))
      return std::nullopt;
    for (int i = 0; i < nrPrograms; ++i)
      out.programMap.push_back(pgc[progOff + i]);
  }

  if (nrCells > 0) {
    if (!rangeIn(ifo, length, offset + cellOff, size_t(nrCells) * 24) ||
        !rangeIn(ifo, length, offset + cellPosOff, size_t(nrCells) * 4))
      return std::nullopt;
    for (int i = 0; i < nrCells; ++i) {
      const uint8_t *cp = pgc + cellOff + size_t(i) * 24;
      const uint8_t *pos = pgc + cellPosOff + size_t(i) * 4;
      CellInfo cell;
      cell.number = i + 1;
      cell.category0 = cp[0];
      cell.category1 = cp[1];
      cell.stillTime = cp[2];
      cell.commandNumber = cp[3];
      cell.duration90k = parseBcdTime90k(cp + 4);
      cell.firstSector = read32BE(cp + 8);
      cell.firstIlvuEndSector = read32BE(cp + 12);
      cell.lastVobuStartSector = read32BE(cp + 16);
      cell.lastSector = read32BE(cp + 20);
      cell.vobId = read16BE(pos);
      cell.cellId = pos[3];
      out.cells.push_back(cell);
    }
  }
  return out;
}

// Menu PGCI UT (VMGM/VTSM) to PGCs numbered cumulatively across language units, in table order.
std::vector<Pgc> parseMenuUt(const std::vector<uint8_t> &ifo, size_t pointerOffset) {
  std::vector<Pgc> result;
  if (ifo.size() < pointerOffset + 4)
    return result;
  uint32_t sector = read32BE(ifo.data() + pointerOffset);
  size_t table = size_t(sector) * kSectorSize;
  if (sector == 0 || !rangeIn(ifo.data(), ifo.size(), table, 8))
    return result;
  const uint8_t *base = ifo.data();
  int nrLu = read16BE(base + table);
  int nextNumber = 1;
  int examined = 0;
  for (int lu = 0; lu < nrLu; ++lu) {
    size_t entry = table + 8 + size_t(lu) * 8;
    if (!rangeIn(base, ifo.size(), entry, 8))
      break;
    size_t luBase = table + read32BE(base + entry + 4);
    if (!rangeIn(base, ifo.size(), luBase, 8))
      continue;
    int nrPgc = read16BE(base + luBase);
    for (int i = 0; i < nrPgc; ++i) {
      if (++examined > kMaxMenuPgcs)
        return result;
      size_t e = luBase + 8 + size_t(i) * 8;
      if (!rangeIn(base, ifo.size(), e, 8))
        break;
      uint8_t category0 = base[e];
      size_t pgcOff = luBase + read32BE(base + e + 4);
      auto pgc = parsePgcSpan(base, ifo.size(), pgcOff);
      if (!pgc)
        continue;
      pgc->number = nextNumber++;
      pgc->entry = (category0 & 0x80) != 0;
      pgc->entryMenuType = category0 & 0x07;
      result.push_back(*pgc);
    }
  }
  return result;
}

std::optional<Pgc> findMenuPgc(const std::vector<uint8_t> &ifo, size_t pointerOffset, int menuType) {
  auto all = parseMenuUt(ifo, pointerOffset);
  for (const auto &pgc : all)
    if (pgc.entry && pgc.entryMenuType == menuType)
      return pgc;
  for (const auto &pgc : all)
    if (pgc.entryMenuType == menuType)
      return pgc;
  return std::nullopt;
}

std::optional<Pgc> titlePgcAt(const std::vector<uint8_t> &ifo, int index) {
  if (ifo.size() < 0xCC + 4)
    return std::nullopt;
  uint32_t sector = read32BE(ifo.data() + 0xCC);
  size_t table = size_t(sector) * kSectorSize;
  if (sector == 0 || !rangeIn(ifo.data(), ifo.size(), table, 8))
    return std::nullopt;
  size_t entry = table + 8 + size_t(index) * 8;
  if (!rangeIn(ifo.data(), ifo.size(), entry, 8))
    return std::nullopt;
  size_t pgcOff = table + read32BE(ifo.data() + entry + 4);
  auto pgc = parsePgcSpan(ifo.data(), ifo.size(), pgcOff);
  if (!pgc)
    return std::nullopt;
  uint8_t category0 = ifo[entry];
  pgc->number = index + 1;
  pgc->entry = (category0 & 0x80) != 0;
  pgc->entryTitleNumber = category0 & 0x7F;
  return pgc;
}

int titlePgcCount(const std::vector<uint8_t> &ifo) {
  if (ifo.size() < 0xCC + 4)
    return 0;
  uint32_t sector = read32BE(ifo.data() + 0xCC);
  size_t table = size_t(sector) * kSectorSize;
  if (sector == 0 || !rangeIn(ifo.data(), ifo.size(), table, 2))
    return 0;
  return read16BE(ifo.data() + table);
}

}

std::optional<Pgc> parsePgc(const uint8_t *ifo, size_t ifoLength, size_t pgcOffset) {
  return parsePgcSpan(ifo, ifoLength, pgcOffset);
}

std::optional<Pgc> parseFirstPlayPgc(const std::vector<uint8_t> &vmg) {
  if (vmg.size() < 0x88)
    return std::nullopt;
  uint32_t offset = read32BE(vmg.data() + 0x84);
  if (offset == 0)
    return std::nullopt;
  auto pgc = parsePgcSpan(vmg.data(), vmg.size(), offset);
  if (pgc)
    pgc->number = 0;
  return pgc;
}

std::optional<Pgc> findVmgMenuPgc(const std::vector<uint8_t> &vmg, int menuType) {
  return findMenuPgc(vmg, 0xC8, menuType);
}

std::optional<Pgc> findVtsMenuPgc(const std::vector<uint8_t> &vts, int menuType) {
  return findMenuPgc(vts, 0xD0, menuType);
}

std::optional<Pgc> findVtsTitleEntryPgc(const std::vector<uint8_t> &vts, int vtsTtn) {
  int count = titlePgcCount(vts);
  std::optional<Pgc> candidate;
  for (int i = 0; i < count; ++i) {
    auto pgc = titlePgcAt(vts, i);
    if (!pgc || pgc->entryTitleNumber != vtsTtn)
      continue;
    if (pgc->entry)
      return pgc;
    if (!candidate)
      candidate = pgc;
  }
  return candidate;
}

std::optional<Pgc> vtsPgcByNumber(const std::vector<uint8_t> &vts, int pgcn) {
  if (pgcn < 1)
    return std::nullopt;
  return titlePgcAt(vts, pgcn - 1);
}

std::optional<Pgc> vmgPgcByNumber(const std::vector<uint8_t> &vmg, int pgcn) {
  for (auto &pgc : parseMenuUt(vmg, 0xC8))
    if (pgc.number == pgcn)
      return pgc;
  return std::nullopt;
}

std::optional<Pgc> vtsMenuPgcByNumber(const std::vector<uint8_t> &vts, int pgcn) {
  for (auto &pgc : parseMenuUt(vts, 0xD0))
    if (pgc.number == pgcn)
      return pgc;
  return std::nullopt;
}

bool vtsPttForTitle(const std::vector<uint8_t> &vts, int vtsTtn, int pttn, int &pgcn, int &pgn) {
  if (vts.size() < 0xC8 + 4 || vtsTtn < 1 || pttn < 1)
    return false;
  uint32_t sector = read32BE(vts.data() + 0xC8);
  size_t table = size_t(sector) * kSectorSize;
  if (sector == 0 || !rangeIn(vts.data(), vts.size(), table, 8))
    return false;
  int nrTitles = read16BE(vts.data() + table);
  if (vtsTtn > nrTitles)
    return false;
  size_t offPos = table + 8 + size_t(vtsTtn - 1) * 4;
  if (!rangeIn(vts.data(), vts.size(), offPos, 4))
    return false;
  size_t startOff = read32BE(vts.data() + offPos);
  size_t endOff = 0;
  if (vtsTtn < nrTitles) {
    size_t nextOffPos = table + 8 + size_t(vtsTtn) * 4;
    if (!rangeIn(vts.data(), vts.size(), nextOffPos, 4))
      return false;
    endOff = read32BE(vts.data() + nextOffPos);
  } else {
    endOff = size_t(read32BE(vts.data() + table + 4)) + 1;
  }
  if (startOff > endOff || !rangeIn(vts.data(), vts.size(), table, endOff))
    return false;
  size_t ptt = table + startOff;
  size_t titleEnd = table + endOff;
  size_t entry = ptt + size_t(pttn - 1) * 4;
  if (entry < ptt || entry > titleEnd || titleEnd - entry < 4)
    return false;
  pgcn = read16BE(vts.data() + entry);
  pgn = read16BE(vts.data() + entry + 2);
  return pgcn > 0 && pgn > 0;
}

bool globalTitleLocation(const std::vector<uint8_t> &vmg, int globalTtn, int &vts, int &vtsTtn) {
  if (vmg.size() < 0xC4 + 4 || globalTtn < 1)
    return false;
  uint32_t sector = read32BE(vmg.data() + 0xC4);
  size_t table = size_t(sector) * kSectorSize;
  if (sector == 0 || !rangeIn(vmg.data(), vmg.size(), table, 8))
    return false;
  int nrTitles = read16BE(vmg.data() + table);
  if (globalTtn > nrTitles)
    return false;
  size_t entry = table + 8 + size_t(globalTtn - 1) * 12;
  if (!rangeIn(vmg.data(), vmg.size(), entry, 12))
    return false;
  vts = vmg[entry + 6];
  vtsTtn = vmg[entry + 7];
  return vts >= 1 && vtsTtn >= 1;
}

bool menuCellAddress(const std::vector<uint8_t> &ifo, bool isVmg, uint16_t vobId, uint8_t cellId,
                     uint32_t &firstSector, uint32_t &lastSector) {
  (void)isVmg;
  // VMGM_C_ADT and VTSM_C_ADT share the 0xD8 pointer offset.
  constexpr size_t ptrOff = 0xD8;
  if (ifo.size() < ptrOff + 4)
    return false;
  uint32_t sector = read32BE(ifo.data() + ptrOff);
  size_t table = size_t(sector) * kSectorSize;
  if (sector == 0 || !rangeIn(ifo.data(), ifo.size(), table, 8))
    return false;
  uint32_t lastByte = read32BE(ifo.data() + table + 4);
  if (lastByte < 8)
    return false;
  size_t count = (size_t(lastByte) + 1 - 8) / 12;
  for (size_t i = 0; i < count; ++i) {
    size_t entry = table + 8 + i * 12;
    if (!rangeIn(ifo.data(), ifo.size(), entry, 12))
      return false;
    if (read16BE(ifo.data() + entry) == vobId && ifo[entry + 2] == cellId) {
      firstSector = read32BE(ifo.data() + entry + 4);
      lastSector = read32BE(ifo.data() + entry + 8);
      return true;
    }
  }
  return false;
}
}
