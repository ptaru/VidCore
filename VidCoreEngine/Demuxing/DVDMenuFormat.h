// Clean-room DVD-Video format types and VM interpreter, implemented from published DVD-Video
// documentation (see docs/clean-room-dvd-navigation.md). No libdvdnav/libdvdread source,
// headers or derivatives were consulted.
#pragma once

#include <array>
#include <cstdint>
#include <functional>
#include <optional>
#include <string>
#include <vector>

namespace vidcore::dvdmenu {

uint16_t read16BE(const uint8_t *p);
uint32_t read32BE(const uint8_t *p);
// DVD BCD time (hh:mm:ss:ff packed bytes) to 90 kHz ticks.
uint64_t parseBcdTime90k(const uint8_t *bcd);

struct NavCommand {
  std::array<uint8_t, 8> bytes{};
  bool operator==(const NavCommand &o) const { return bytes == o.bytes; }
};

// MARK: - PCI / highlight information

struct ButtonInfo {
  int number = 0; // Actual button number (starting button + index).
  int index = 0;  // 0-based index within this VOBU's buttons.
  int colorScheme = 0; // 0 = none, 1..3 = SL_COLI scheme.
  uint16_t xStart = 0, xEnd = 0, yStart = 0, yEnd = 0;
  bool autoAction = false;
  // Authored adjacent button numbers (0 = none) from BTN_IT.
  int up = 0, down = 0, left = 0, right = 0;
  NavCommand command;
  // Big-endian colour schemes: bytes 0..3 selection, 4..7 action.
  uint32_t selectionPalette = 0;
  uint32_t actionPalette = 0;
};

struct HighlightInfo {
  uint8_t status = 0; // hli_ss & 3: 0 none, 1 new, 2 reuse, 3 reuse except commands.
  uint32_t startPtm = 0, endPtm = 0, selectionEndPtm = 0;
  uint16_t buttonMode = 0;
  int startingButton = 1;
  int buttonCount = 0;
  int numericallySelectable = 0;
  int forceSelect = 0; // fosl_btnn, as authored.
  int forceAction = 0; // foac_btnn, as authored.
  std::array<std::array<uint8_t, 8>, 3> schemes{};
  std::vector<ButtonInfo> buttons;
};

struct PciPacket {
  uint32_t nvPckLbn = 0;
  uint16_t vobuCategory = 0;
  uint32_t uopControl = 0;
  uint32_t startPtm = 0, endPtm = 0, sequenceEndPtm = 0;
  uint64_t cellElapsed90k = 0;
  HighlightInfo hli;
};

struct DsiPacket {
  uint32_t nvPckScr = 0;
  uint32_t nvPckLbn = 0;
  uint32_t vobuEa = 0; // Relative offset to last sector of this VOBU.
  uint16_t vobId = 0;
  uint8_t cellId = 0;
  uint64_t cellElapsed90k = 0;
  uint16_t smlCategory = 0;
  uint32_t ilvuEa = 0;
  uint32_t nextIlvuSa = 0;
  uint32_t vobVideoStartPtm = 0, vobVideoEndPtm = 0;
};

bool isNavPackSector(const uint8_t *sector, size_t length);
bool parsePciPacket(const uint8_t *sector, size_t length, PciPacket &out);
bool parseDsiPacket(const uint8_t *sector, size_t length, DsiPacket &out);

enum class Direction { Up, Down, Left, Right };

// Resolves the button selected by a direction press: authored BTN_IT adjacency wins, else
// nearest button centre in that direction; currentNumber when no other button qualifies.
int buttonNumberInDirection(const HighlightInfo &hli, int currentNumber, Direction dir);
int buttonNumberAtPoint(const HighlightInfo &hli, int x, int y); // 0 = none.
int highlightIndexForNumber(const HighlightInfo &hli, int number); // -1 = none.

// MARK: - PGC

struct CellInfo {
  int number = 0; // 1-based index within the PGC.
  uint16_t vobId = 0;
  uint8_t cellId = 0;
  uint8_t category0 = 0, category1 = 0;
  uint8_t stillTime = 0; // Seconds, 255 = infinite.
  uint8_t commandNumber = 0;
  uint64_t duration90k = 0;
  uint32_t firstSector = 0, firstIlvuEndSector = 0, lastVobuStartSector = 0, lastSector = 0;
};

struct Pgc {
  int number = 0; // 1-based within its table/domain (0 for First Play).
  bool entry = false;
  int entryMenuType = 0;    // Menu PGCs: VMGM 2; VTSM 3..7.
  int entryTitleNumber = 0; // Title PGCs: VTS title number.
  int nextPgc = 0, prevPgc = 0, goUpPgc = 0;
  uint32_t prohibitedOps = 0; // PGC_UOP_CTL; bit n prohibits user operation n.
  uint8_t stillTime = 0;
  uint64_t duration90k = 0;
  std::array<uint16_t, 8> audioControl{};                  // PGC_AST_CTL.
  std::array<std::array<uint8_t, 4>, 32> subpControl{};    // PGC_SPST_CTL.
  std::array<uint32_t, 16> clut{};                         // Big-endian YCrCb entries.
  std::vector<NavCommand> preCommands, postCommands, cellCommands;
  std::vector<uint8_t> programMap; // Entry cell number per program.
  std::vector<CellInfo> cells;
};

std::optional<Pgc> parsePgc(const uint8_t *ifo, size_t ifoLength, size_t pgcOffset);
std::optional<Pgc> parseFirstPlayPgc(const std::vector<uint8_t> &vmg);
std::optional<Pgc> findVmgMenuPgc(const std::vector<uint8_t> &vmg, int menuType);
std::optional<Pgc> findVtsMenuPgc(const std::vector<uint8_t> &vts, int menuType);
std::optional<Pgc> findVtsTitleEntryPgc(const std::vector<uint8_t> &vts, int vtsTtn);
std::optional<Pgc> vtsPgcByNumber(const std::vector<uint8_t> &vts, int pgcn);
std::optional<Pgc> vmgPgcByNumber(const std::vector<uint8_t> &vmg, int pgcn);
std::optional<Pgc> vtsMenuPgcByNumber(const std::vector<uint8_t> &vts, int pgcn);
bool vtsPttForTitle(const std::vector<uint8_t> &vts, int vtsTtn, int pttn, int &pgcn, int &pgn);
bool globalTitleLocation(const std::vector<uint8_t> &vmg, int globalTtn, int &vts, int &vtsTtn);
// Menu cell address table (VMGM_C_ADT when isVmg, otherwise VTSM_C_ADT).
bool menuCellAddress(const std::vector<uint8_t> &ifo, bool isVmg, uint16_t vobId, uint8_t cellId,
                     uint32_t &firstSector, uint32_t &lastSector);

} // namespace vidcore::dvdmenu
