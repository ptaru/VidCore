// Clean-room DVD VM registers and command interpreter from published DVD-Video documentation;
// see docs/clean-room-dvd-navigation.md.
#pragma once

#import "DVDMenuFormat.h"

#include <functional>
#include <string>

namespace vidcore::dvdmenu {

enum class TransferKind {
  None,
  Exit,
  Resume,
  SameDomainPgc,
  SameDomainCell,
  SameDomainProgram,
  TailPgc,
  LinkPttn,
  JumpTitle,
  JumpVtsTitle,
  JumpVtsPtt,
  JumpSsFp,
  JumpSsVmgmMenu,
  JumpSsVmgmPgc,
  JumpSsVtsm,
  CallSsFp,
  CallSsVmgmMenu,
  CallSsVmgmPgc,
  CallSsVtsm,
};

struct Transfer {
  TransferKind kind = TransferKind::None;
  int pgcn = 0;
  int cell = 0;
  int program = 0;
  int ptt = 0;
  int titleNumber = 0;    // Global title (JumpTitle) or VTS title (JumpVts*).
  int vts = 0;            // JumpSsVtsm titleset (0 = current/last).
  int vtsTitleNumber = 0; // JumpSsVtsm SPRM 5 value.
  int menuType = 0;       // VMGM 2; VTSM 3..7.
  int rsmCell = 0;        // CallSS resume-cell override.
  int hlButton = 0;       // Highlight requested by the link, 0 = unchanged.
  bool fromGoUp = false;  // Resume requested by LinkGoUpPGC to 0xFFFF.
};

struct VmContext {
  const Pgc *pgc = nullptr;
  int currentCell = 1;
  int currentProgram = 1;
};

struct VmOutcome {
  bool ok = true;
  std::string error;
  bool hasTransfer = false;
  Transfer transfer;
};

class Vm {
public:
  uint16_t gprm[16] = {};
  uint16_t sprm[24] = {};
  // Monotonic seconds source for counter-mode GPRMs; defaults to steady_clock.
  std::function<double()> nowSeconds;
  // Incremented by every SetNVTMR, so the engine can tell a (re)armed timer
  // from its own countdown writes to SPRM 9.
  uint32_t navTimerGeneration = 0;

  Vm();

  VmOutcome executeList(const std::vector<NavCommand> &commands, const VmContext &ctx);
  VmOutcome executeOne(const NavCommand &command, const VmContext &ctx);

  // Reads a GPRM (0x00-0x0F) or SPRM (0x80-0x97) by code; false for invalid codes without
  // changing `value`.
  bool readRegister(uint8_t code, uint16_t &value) const;
  int highlightedButton() const { return sprm[8] >> 10; }
  void setHighlightedButton(int number);

private:
  struct Failure {
    std::string message;
  };

  uint16_t readRegOrThrow(uint8_t code);
  void applySetOperation(int dest, int op, uint16_t srcValue, uint8_t srcRegisterCode,
                         bool srcIsRegister);
  bool evaluateCompare(int cmpOp, uint16_t lhs, uint16_t rhs);
  // Executes a link (subset kinds 0..16 via kind 1, or kinds 4..7).
  Transfer linkTransfer(int linkKind, int byte6, int byte7, const VmContext &ctx,
                        bool &hasTransfer);

  bool counterMode[16] = {};
  uint16_t counterBase[16] = {};
  double counterStart[16] = {};
  uint64_t rngState = 0;

  double now() const;
  uint16_t gprmValue(int index) const;
  void setGprm(int index, uint16_t value);
  uint16_t randomUpTo(uint16_t maxValue);
};

} // namespace vidcore::dvdmenu
